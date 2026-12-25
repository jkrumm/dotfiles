DOTFILES_DIR := $(shell pwd)
# Setup writes DOTFILES_DIR into host links and LaunchAgent plists, so a linked worktree
# refuses the write goals (scripts/deploy-guard.sh names the main checkout's make -C line).
# Parse-time, so no recipe runs before the refusal.
_HOST_WRITE_GOAL := $(firstword $(filter setup %-setup agent-reload _agent-converge _setup-% _link _render-plists,$(MAKECMDGOALS)))
ifneq ($(_HOST_WRITE_GOAL),)
_HOST_WRITE_RC := $(shell bash $(DOTFILES_DIR)/scripts/deploy-guard.sh $(DOTFILES_DIR) $(_HOST_WRITE_GOAL); echo $$?)
ifneq ($(_HOST_WRITE_RC),0)
$(error $(if $(filter 1,$(_HOST_WRITE_RC)),make $(_HOST_WRITE_GOAL) refused: run it from the main checkout,make $(_HOST_WRITE_GOAL) stopped: deploy-guard could not read the checkout's git state (see above)))
endif
endif
CLAUDE_DIR   := $(HOME)/.claude
SOURCEROOT   := $(HOME)/SourceRoot
# The software-factory checkout: source of the Claude Code hooks (_render-settings) and the Herdr glance mod.
FACTORY_DIR  ?= $(HOME)/SourceRoot/software-factory
BREW_PREFIX  := $(shell brew --prefix 2>/dev/null || echo /opt/homebrew)

# Resolve a Homebrew service's plist/label under EITHER name it may carry.
# Homebrew 6 renamed `homebrew.mxcl.<name>` to `sh.brew.<name>`, and the rename
# lands on the next `brew services start|restart`, not at upgrade time — so both
# names are live across these two machines. Recipes run under /bin/sh, hence the
# CLI form rather than sourcing; resolved AT RECIPE TIME rather than via
# $(shell ...) because `make setup` itself restarts services and thereby renames
# their plists mid-run. See scripts/lib/brew-service.sh.
BREW_SERVICE := bash $(DOTFILES_DIR)/scripts/lib/brew-service.sh

# Data half of the headless secrets system (schemas + encrypted cache) —
# see ~/SourceRoot/dotfiles-private, override for testing/alternate checkouts.
SECRETS_PRIVATE_REPO ?= $(HOME)/SourceRoot/dotfiles-private

# Colima (Docker runtime VM — replaces OrbStack/Docker Desktop).
# These are ceilings (not reservations): idle VM holds ~1.3GB regardless;
# CPU is time-shared (free when idle). Bump for heavy stacks:
#   COLIMA_MEMORY=10 make colima-restart
# Defaults key on the secrets-backend marker, like brew-upgrade.sh: the dev host
# (cache) runs the real stacks and gets 4/5/60, CPU/memory/disk (VZ never balloons memory back: 16 held ~16 GB resident, 12 kept swap at 22 %, 6 held 6.1 GB resident while the guest used 1.5 GB and kept 4.4 GB as page cache the host cannot reclaim; 3.5 since 2026-12-01, 5 since 2026-12-20: 11 global OOM kills in the guest in three days at 3.5, docs/devhost-health.md §Memory budget); the MacBook (op) rarely runs
# Docker and gets 2/4/30. colima-restart writes cpu/memory back into the
# persisted colima.yaml, so a single machine-agnostic default would silently
# resize the other machine on its next restart.
SECRETS_BACKEND := $(shell tr -d '[:space:]' < $(HOME)/.config/secrets/backend 2>/dev/null)
ifeq ($(SECRETS_BACKEND),op)
COLIMA_CPU    ?= 2
COLIMA_MEMORY ?= 4
COLIMA_DISK   ?= 30
else
COLIMA_CPU    ?= 4
COLIMA_MEMORY ?= 5
COLIMA_DISK   ?= 60
endif

# kiri — the container-runtime trial beside Colima (docs/kiri-trial.md). Pinned release, its
# tarball's sha256 (from the release's SHA256SUMS) and the Developer ID team that signs it.
KIRI_VERSION    := 0.2.0
KIRI_SHA256     := f37a497c2c0d6da586bb5f5a74cafd2f320bbe8de9a4dc25b94ff56f961859ba
KIRI_TEAM       := Z44N5GDT9Q
KIRI_MEMORY_MIB ?= 2048
KIRI_IDLE_SECS  ?= 60
# Apple's container, the trial's second candidate: the signed installer pkg, expanded and never installed.
CONTAINER_VERSION := 1.7.1
CONTAINER_SHA256  := b6739caf3d47ca53a78f1a7edf32521420a75c7941838c3cefa75f30b80f5a97
CONTAINER_TEAM    := UPBK2H6LZM
CONTAINER_ENV     := CONTAINER_VERSION=$(CONTAINER_VERSION) CONTAINER_SHA256=$(CONTAINER_SHA256) CONTAINER_TEAM=$(CONTAINER_TEAM)
KIRI_ENV        := KIRI_VERSION=$(KIRI_VERSION) KIRI_SHA256=$(KIRI_SHA256) KIRI_TEAM=$(KIRI_TEAM) KIRI_MEMORY_MIB=$(KIRI_MEMORY_MIB) KIRI_IDLE_SECS=$(KIRI_IDLE_SECS)

# xcaddy + the Cloudflare DNS module, used by `make caddy-dns-build` to bake
# DNS-01 support into the Homebrew Caddy binary (stock Homebrew Caddy ships
# zero DNS provider modules). An exact version pin: xcaddy fetches and compiles arbitrary Go modules on every
# invocation, so an upgrade has to be a reviewed diff of these lines, not
# whatever `@latest` resolves to on the day it happens to run.
XCADDY_VERSION           ?= v0.4.7
CADDY_DNS_MODULE         ?= github.com/caddy-dns/cloudflare
CADDY_DNS_MODULE_VERSION ?= v0.2.4

# fallow — the static analyzer behind /analyze and agw's check
# steps. npm-global (needs Node on PATH, so not Brewfile-managed); pinned so an
# upgrade is a reviewed diff of this line, never whatever `npm install -g`
# resolves to on the day it runs.
FALLOW_VERSION := 3.38.1

# playwright-cli — drives the shared headless Chrome (`shared-chrome`, agents/browser.md) over CDP: one
# isolated context per agent, ~22 tokens of tool schema where chrome-devtools-mcp costs ~5.9k. npm-global
# like fallow and pinned the same way; it attaches to a running Chrome and downloads no browser.
PLAYWRIGHT_CLI_VERSION := 0.1.24

# chrome-devtools — the command-line client of chrome-devtools-mcp, for what playwright-cli cannot do: performance
# traces with insights, Lighthouse, computed CSS (agents/browser.md). It attaches to the shared Chrome through its own
# background daemon, one per user, owned by `shared-chrome devtools`; no MCP server is registered anywhere. npm-global, pinned like playwright-cli.
# The package also ships `chrome-devtools-mcp`; only the CLI is linked. Checked on the mini: docs/browser.md §chrome-devtools CLI.
CHROME_DEVTOOLS_VERSION := 1.13.0

# pymobiledevice3 — physical-iPhone screenshots/syslog without Xcode's GUI (`developer
# core-device screen-capture screenshot`); not in Homebrew. A uv tool, pinned like fallow.
# xcodes (Xcode manager) ships from scripts/install-xcodes.sh (pinned, sha256 + signature).
PYMOBILEDEVICE3_VERSION := 11.50.0

# ============================================================================
# Setup — idempotent, safe to run on a fresh machine or re-run after changes
# Existing real files are backed up to <file>.bak before being replaced.
# ============================================================================

.PHONY: setup
setup:
	@echo ""
	@echo "  Setting up dotfiles..."
	@echo ""
	@$(MAKE) --no-print-directory _check-prereqs
	@$(MAKE) --no-print-directory _setup-brew
	@$(MAKE) --no-print-directory _setup-packages
	@$(MAKE) --no-print-directory _setup-claude
	@$(MAKE) --no-print-directory _setup-config
	@$(MAKE) --no-print-directory _setup-hooks
	@$(MAKE) --no-print-directory _setup-scripts
	@$(MAKE) --no-print-directory _setup-zshenv
	@$(MAKE) --no-print-directory _setup-skills
	@$(MAKE) --no-print-directory _setup-imgcli
	@$(MAKE) --no-print-directory _setup-settings
	@$(MAKE) --no-print-directory _setup-gitignore
	@$(MAKE) --no-print-directory _setup-ghostty
	@$(MAKE) --no-print-directory _setup-tools
	@$(MAKE) --no-print-directory _setup-caddy
	@$(MAKE) --no-print-directory _setup-browser
	@$(MAKE) --no-print-directory _setup-opencode
	@$(MAKE) --no-print-directory _setup-op-token
	@$(MAKE) --no-print-directory _setup-secrets
	@$(MAKE) --no-print-directory _setup-sdk-keys
	@$(MAKE) --no-print-directory _setup-ssh
	@$(MAKE) --no-print-directory _setup-tinycast
	@$(MAKE) --no-print-directory _setup-appearance-sync
	@$(MAKE) --no-print-directory runner-mode-setup
	@# Warn only: on the MacBook it reads two refs with Touch ID, which a setup without the owner cannot answer.
	@$(MAKE) --no-print-directory agent-setup || echo "    ✗ agent-setup failed — rerun: make agent-setup"
	@$(MAKE) --no-print-directory basalt-lab-setup
	@$(MAKE) --no-print-directory _setup-rules
	@$(MAKE) --no-print-directory _setup-agents
	@$(MAKE) --no-print-directory _setup-output-styles
	@$(MAKE) --no-print-directory _setup-factory-post-deploy
	@$(MAKE) --no-print-directory _setup-epos-vpn-ask-hook
	@$(MAKE) --no-print-directory claude-accounts-setup
	@$(MAKE) --no-print-directory claude-accounts-poll-setup
	@$(MAKE) --no-print-directory _setup-usage-tracker
	@$(MAKE) --no-print-directory jobrun-canary-setup
	@$(MAKE) --no-print-directory mini-apps-setup
	@$(MAKE) --no-print-directory basalt-reference-setup
	@$(MAKE) --no-print-directory mail-core-setup
	@$(MAKE) --no-print-directory argo-cli-setup
	@$(MAKE) --no-print-directory argo-door-setup
	@$(MAKE) --no-print-directory log-rotate-setup
	@$(MAKE) --no-print-directory brain-sync-setup
	@$(MAKE) --no-print-directory sccache-setup
	@$(MAKE) --no-print-directory disk-sweep-setup
	@$(MAKE) --no-print-directory disk-sweep-fstrim-setup
	@$(MAKE) --no-print-directory disk-budget-setup
	@$(MAKE) --no-print-directory ui-sdk-watch-setup
	@$(MAKE) --no-print-directory presence-sync-setup
	@$(MAKE) --no-print-directory door-check-setup
	@$(MAKE) --no-print-directory doctor-signals-setup
	@$(MAKE) --no-print-directory check-record-setup
	@$(MAKE) --no-print-directory browser-reap-setup
	@$(MAKE) --no-print-directory photos-analysis-off
	@$(MAKE) --no-print-directory host-churn-setup
	@$(MAKE) --no-print-directory vps-steps-trim-setup
	@$(MAKE) --no-print-directory ext-mirror-setup
	@$(MAKE) --no-print-directory hl-manifest-setup
	@$(MAKE) --no-print-directory agent-history-setup
	@$(MAKE) --no-print-directory macwhisper-export-setup
	@$(MAKE) --no-print-directory shared-chrome-setup
	@$(MAKE) --no-print-directory smb-keepalive-setup
	@$(MAKE) --no-print-directory forklift-setup
	@$(MAKE) --no-print-directory fseventsd-watch-setup
	@$(MAKE) --no-print-directory hc-events-setup
	@$(MAKE) --no-print-directory hc-resume-setup
	@$(MAKE) --no-print-directory hc-reap-setup
	@$(MAKE) --no-print-directory restart-resume-setup
	@$(MAKE) --no-print-directory drift-check-setup
	@$(MAKE) --no-print-directory _setup-colima
	@$(MAKE) --no-print-directory _setup-external-volume
	@$(MAKE) --no-print-directory pg-process-type
	@echo ""
	@echo "  Done. Reload your shell: source ~/.zshrc"
	@echo ""

.PHONY: _setup-factory-post-deploy
# The factory's deploy runs ~/.config/factory/post-deploy after a healthy deploy; ours tells the MacBook to pull the
# live jk-glance. Mini only (backend marker == cache): the MacBook has no factory release and no `ssh iumac` key.
_setup-factory-post-deploy:
	@if [ "$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || true)" = "cache" ]; then \
		echo "  Factory post-deploy hook..."; \
		mkdir -p "$(HOME)/.config/factory"; \
		chmod +x $(DOTFILES_DIR)/scripts/factory-post-deploy.sh; \
		$(MAKE) --no-print-directory _link \
			SRC="$(DOTFILES_DIR)/scripts/factory-post-deploy.sh" \
			DST="$(HOME)/.config/factory/post-deploy"; \
	fi

.PHONY: _setup-epos-vpn-ask-hook
# epos-tool-athena's VPN supervisor hands a needed Okta login to VPN_ASK_HUMAN, which its .env.local points at
# ~/.config/epos-vpn/ask-hook.sh. The wrapper is tracked here, not in that repo. Mini only (backend marker == cache).
_setup-epos-vpn-ask-hook:
	@if [ "$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || true)" = "cache" ]; then \
		echo "  epos VPN ask hook..."; \
		mkdir -p "$(HOME)/.config/epos-vpn"; \
		chmod +x $(DOTFILES_DIR)/scripts/epos-vpn-ask-hook.sh; \
		$(MAKE) --no-print-directory _link \
			SRC="$(DOTFILES_DIR)/scripts/epos-vpn-ask-hook.sh" \
			DST="$(HOME)/.config/epos-vpn/ask-hook.sh"; \
	fi

.PHONY: _check-prereqs
_check-prereqs:
	@echo "  Checking prerequisites..."
	@if [ ! -d "/Applications/1Password.app" ] && [ ! -d "$(HOME)/Applications/1Password.app" ]; then \
		echo ""; \
		echo "  ✗ 1Password app not found."; \
		echo ""; \
		echo "    Install 1Password before running make setup:"; \
		echo "      https://1password.com/downloads/mac/"; \
		echo ""; \
		echo "    Then install the CLI integration:"; \
		echo "      System Preferences → 1Password → Developer → Enable CLI"; \
		echo ""; \
		exit 1; \
	fi
	@if ! command -v op >/dev/null 2>&1; then \
		echo ""; \
		echo "  ✗ 1Password CLI (op) not found."; \
		echo ""; \
		echo "    Enable the CLI in 1Password:"; \
		echo "      System Preferences → 1Password → Developer → Enable CLI"; \
		echo ""; \
		exit 1; \
	fi
	@echo "    ✓ 1Password app + CLI ready"

.PHONY: _setup-brew
_setup-brew:
	@echo "  Homebrew..."
	@if command -v brew >/dev/null 2>&1; then \
		echo "    · brew $$(brew --version | head -1) (ok)"; \
	else \
		echo "    Installing Homebrew..."; \
		/bin/bash -c "$$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"; \
		echo "    ✓ Homebrew installed"; \
	fi

.PHONY: _setup-packages
_setup-packages:
	@echo "  Brew packages (Brewfile)..."
	@# Single source of truth for every brew-managed package (taps, formulae, casks).
	@# Idempotent: installs only what is missing. npm-global + uv tools are installed
	@# later by their own steps (they need Node/uv on PATH, not ready this early).
	@# HOMEBREW_REQUIRE_TAP_TRUST=1 (config/zsh/brew.zsh) makes `brew bundle` REFUSE any
	@# declared third-party tap that isn't trusted yet — which aborts the ENTIRE bundle on
	@# a fresh machine (silently skipping colima/docker/etc.). Trust exactly the taps the
	@# Brewfile declares first — self-maintaining, no hardcoded list, only the vetted manifest.
	@grep -E '^tap "' $(DOTFILES_DIR)/Brewfile | sed -E 's/^tap "([^"]+)".*/\1/' | while read -r t; do \
		brew trust "$$t" >/dev/null 2>&1 && echo "    · trusted tap $$t" || true; \
	done
	@brew bundle install --file=$(DOTFILES_DIR)/Brewfile --no-upgrade \
		&& echo "    ✓ Brewfile satisfied" \
		|| echo "    ✗ brew bundle failed — run: make brew-check"
	@# A fresh machine needs caddy pinned from the first bundle install —
	@# otherwise the first bare `brew upgrade` anyone runs reverts the caddy DNS
	@# module before `make caddy-dns-build` has ever run once. See brew-upgrade.sh.
	@bash $(DOTFILES_DIR)/scripts/brew-upgrade.sh --pins-only

.PHONY: _setup-claude
_setup-claude:
	@echo "  Claude Code..."
	@if command -v claude >/dev/null 2>&1; then \
		echo "    · claude $$(claude --version 2>/dev/null | head -1) (ok)"; \
	else \
		echo "    Installing Claude Code..."; \
		curl -fsSL https://claude.ai/install.sh | bash; \
		echo "    ✓ Claude Code installed"; \
	fi

.PHONY: _setup-config
_setup-config:
	@echo "  Config..."
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/global.CLAUDE.md" \
		DST="$(CLAUDE_DIR)/CLAUDE.md"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/zshrc" \
		DST="$(HOME)/.zshrc"
	@mkdir -p $(HOME)/.zsh
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/zsh" \
		DST="$(HOME)/.zsh/conf.d"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/gitconfig" \
		DST="$(HOME)/.gitconfig"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/gitconfig-personal" \
		DST="$(HOME)/.gitconfig-personal"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/gitconfig-work" \
		DST="$(HOME)/.gitconfig-work"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/bunfig.toml" \
		DST="$(HOME)/.bunfig.toml"
	@mkdir -p $(HOME)/.config
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/starship.toml" \
		DST="$(HOME)/.config/starship.toml"
	@# opencode: link the FILES, never the config directory itself — opencode
	@# installs its plugin node_modules/package.json next to them there,
	@# machine-local state. The themes/ SUBDIRECTORY is linked as a dir
	@# (its own scan target, globbed with symlink:true) so adding a theme is
	@# a file in the repo and nothing else.
	@mkdir -p $(HOME)/.config/opencode
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/opencode/opencode.json" \
		DST="$(HOME)/.config/opencode/opencode.json"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/opencode/tui.json" \
		DST="$(HOME)/.config/opencode/tui.json"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/opencode/themes" \
		DST="$(HOME)/.config/opencode/themes"
	@# plugins/: link our FILE only. protect-branches.js is retired (claude-guards runs its hook): drop its link.
	@mkdir -p $(HOME)/.config/opencode/plugins
	@if [ -L "$(HOME)/.config/opencode/plugins/protect-branches.js" ]; then rm -f "$(HOME)/.config/opencode/plugins/protect-branches.js"; echo "    · removed retired plugin link protect-branches.js"; fi
	@if [ -L "$(HOME)/.config/opencode/plugins/sol-cache.js" ]; then rm -f "$(HOME)/.config/opencode/plugins/sol-cache.js"; echo "    · removed retired plugin link sol-cache.js"; fi
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/opencode/plugins/claude-hooks.js" \
		DST="$(HOME)/.config/opencode/plugins/claude-hooks.js"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/opencode/plugins/claude-guards.js" \
		DST="$(HOME)/.config/opencode/plugins/claude-guards.js"
	@# agent/: RENDERED, not linked — OpenCode rejects Claude's subagent frontmatter.
	@python3 $(DOTFILES_DIR)/scripts/opencode-agents.py

.PHONY: _setup-tools
_setup-tools:
	@echo "  Tools..."
	@# Brew CLIs (jq gh fzf zoxide wtp fnm uv age python@3.14 bun) come from the
	@# Brewfile via _setup-packages. Confirm they resolve; flag drift if not.
	@for t in jq gh fzf zoxide wtp fnm uv age bun; do \
		command -v $$t >/dev/null 2>&1 && echo "    ✓ $$t" || echo "    ✗ $$t [missing — run: make brew-check]"; \
	done
	@# python@3.14 ships from the Brewfile; prune older pythons if nothing depends on them
	@for old in python@3.11 python@3.12 python@3.13; do \
		if brew list "$$old" &>/dev/null; then \
			if [ -z "$$(brew uses --installed "$$old" 2>/dev/null)" ]; then \
				brew uninstall "$$old" && echo "    ✓ removed $$old (no dependents)"; \
			else \
				echo "    · $$old kept (required by: $$(brew uses --installed $$old | tr '\n' ' '))"; \
			fi; \
		fi; \
	done
	@# fallow — npm global (not brew: needs Node on PATH), pinned to FALLOW_VERSION.
	@# Linked into ~/.local/bin as well: the fnm-global bin dir is a per-shell
	@# multishell path that a LaunchAgent (agw's `which fallow`) never sees.
	@if [ "$$(fallow --version 2>/dev/null | head -1 | awk '{print $$2}')" = "$(FALLOW_VERSION)" ]; then \
		echo "    · fallow $(FALLOW_VERSION) (ok)"; \
	else \
		npm install -g "fallow@$(FALLOW_VERSION)" >/dev/null 2>&1 \
			&& echo "    ✓ fallow $(FALLOW_VERSION) installed" \
			|| echo "    ✗ fallow install failed — npm install -g fallow@$(FALLOW_VERSION)"; \
	fi
	@mkdir -p "$(HOME)/.local/bin"
	@FALLOW_BIN="$$(npm prefix -g 2>/dev/null)/bin/fallow"; \
	if [ -x "$$FALLOW_BIN" ]; then \
		$(MAKE) --no-print-directory _link SRC="$$FALLOW_BIN" DST="$(HOME)/.local/bin/fallow"; \
	fi
	@# playwright-cli — npm global, pinned, linked into ~/.local/bin like fallow (a subagent's PATH has no fnm shell).
	@if [ "$$(playwright-cli --version 2>/dev/null | head -1 | tr -d '[:space:]')" = "$(PLAYWRIGHT_CLI_VERSION)" ]; then \
		echo "    · playwright-cli $(PLAYWRIGHT_CLI_VERSION) (ok)"; \
	else \
		npm install -g "@playwright/cli@$(PLAYWRIGHT_CLI_VERSION)" >/dev/null 2>&1 \
			&& echo "    ✓ playwright-cli $(PLAYWRIGHT_CLI_VERSION) installed" \
			|| echo "    ✗ playwright-cli install failed — npm install -g @playwright/cli@$(PLAYWRIGHT_CLI_VERSION)"; \
	fi
	@PW_BIN="$$(npm prefix -g 2>/dev/null)/bin/playwright-cli"; \
	if [ -x "$$PW_BIN" ]; then \
		$(MAKE) --no-print-directory _link SRC="$$PW_BIN" DST="$(HOME)/.local/bin/playwright-cli"; \
	fi
	@# chrome-devtools — npm global, pinned, only the CLI linked (the package's MCP binary stays unlinked).
	@if [ "$$(chrome-devtools --version 2>/dev/null | head -1 | tr -d '[:space:]')" = "$(CHROME_DEVTOOLS_VERSION)" ]; then \
		echo "    · chrome-devtools $(CHROME_DEVTOOLS_VERSION) (ok)"; \
	else \
		npm install -g "chrome-devtools-mcp@$(CHROME_DEVTOOLS_VERSION)" >/dev/null 2>&1 \
			&& echo "    ✓ chrome-devtools $(CHROME_DEVTOOLS_VERSION) installed" \
			|| echo "    ✗ chrome-devtools install failed — npm install -g chrome-devtools-mcp@$(CHROME_DEVTOOLS_VERSION)"; \
	fi
	@CDT_BIN="$$(npm prefix -g 2>/dev/null)/bin/chrome-devtools"; \
	if [ -x "$$CDT_BIN" ]; then \
		$(MAKE) --no-print-directory _link SRC="$$CDT_BIN" DST="$(HOME)/.local/bin/chrome-devtools"; \
	fi
	@# Apple toolchain (iris): xcodegen comes from the Brewfile; xcodes + pymobiledevice3 below.
	@bash $(DOTFILES_DIR)/scripts/install-xcodes.sh || echo "    ✗ xcodes install failed — bash scripts/install-xcodes.sh"
	@if [ "$$(uv tool list 2>/dev/null | awk '$$1=="pymobiledevice3"{print $$2}')" = "v$(PYMOBILEDEVICE3_VERSION)" ]; then \
		echo "    · pymobiledevice3 $(PYMOBILEDEVICE3_VERSION) (ok)"; \
	else \
		uv tool install --force "pymobiledevice3==$(PYMOBILEDEVICE3_VERSION)" >/dev/null 2>&1 \
			&& echo "    ✓ pymobiledevice3 $(PYMOBILEDEVICE3_VERSION) installed" \
			|| echo "    ✗ pymobiledevice3 install failed — uv tool install pymobiledevice3==$(PYMOBILEDEVICE3_VERSION)"; \
	fi

.PHONY: _setup-caddy
_setup-caddy:
	@echo "  Caddy (local HTTPS reverse proxy)..."
	@# caddy installed via Brewfile (_setup-packages); this step links config + runs the service
	@echo "    ✓ caddy $$(caddy version 2>/dev/null | head -1)"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/Caddyfile" \
		DST="$(BREW_PREFIX)/etc/Caddyfile"
	@# Clean up any root-owned Caddy data left in user Library from earlier failed runs
	@CADDY_LIB="$(HOME)/Library/Application Support/Caddy"; \
	if [ -d "$$CADDY_LIB" ] && [ "$$(stat -f %Su "$$CADDY_LIB" 2>/dev/null)" = "root" ]; then \
		sudo rm -rf "$$CADDY_LIB" && echo "    ✓ removed stale root-owned Caddy data"; \
	fi
	@# Start Caddy as LaunchDaemon (root — required for port 443)
	@# LaunchDaemon plist sets HOME=/opt/homebrew/var/lib so CA lands there
	@sudo brew services restart caddy >/dev/null 2>&1 \
		&& echo "    ✓ caddy service" \
		|| $(MAKE) --no-print-directory _daemon-running-or-fail \
			SERVICE=caddy NAME="caddy service" \
			HINT="sudo brew services restart caddy"
	@# Trust Caddy local CA — caddy trust handles keychain install + NSS
	@if security dump-trust-settings -d 2>/dev/null | grep -q "Caddy"; then \
		echo "    · Caddy CA trusted (ok)"; \
	else \
		sudo caddy trust \
			&& echo "    ✓ Caddy CA trusted" \
			|| echo "    ✗ CA trust failed — re-run: sudo caddy trust"; \
	fi
	@echo "  dnsmasq (wildcard *.test → 127.0.0.1)..."
	@# dnsmasq installed via Brewfile (_setup-packages); this step configures + runs it
	@echo "    ✓ dnsmasq present"
	@# Add wildcard entry (idempotent)
	@if grep -q "address=/.test/127.0.0.1" "$(BREW_PREFIX)/etc/dnsmasq.conf" 2>/dev/null; then \
		echo "    · *.test wildcard (ok)"; \
	else \
		echo "address=/.test/127.0.0.1" >> "$(BREW_PREFIX)/etc/dnsmasq.conf"; \
		echo "    ✓ *.test wildcard added to dnsmasq.conf"; \
	fi
	@# Register *.test resolver with macOS (one-time sudo)
	@if [ -f "/etc/resolver/test" ]; then \
		echo "    · /etc/resolver/test (ok)"; \
	else \
		sudo mkdir -p /etc/resolver && printf "nameserver 127.0.0.1\n" | sudo tee /etc/resolver/test >/dev/null; \
		echo "    ✓ /etc/resolver/test created"; \
	fi
	@sudo brew services restart dnsmasq >/dev/null 2>&1 \
		&& echo "    ✓ dnsmasq service" \
		|| $(MAKE) --no-print-directory _daemon-running-or-fail \
			SERVICE=dnsmasq NAME="dnsmasq service" \
			HINT="sudo brew services restart dnsmasq"
	@# sleepwatcher (from Brewfile) fires wakeup.sh on sleep wake → caddy reload
	@brew services start sleepwatcher >/dev/null 2>&1 || brew services restart sleepwatcher >/dev/null 2>&1 || true
	@echo "    ✓ sleepwatcher service"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/wakeup.sh" \
		DST="$(HOME)/.wakeup"
	@chmod +x $(DOTFILES_DIR)/scripts/wakeup.sh

.PHONY: _setup-op-token
# Biometric sign-in has no meaning on the cache backend: `op` is not signed in
# there and the fallback below (`op vault list`) blocks forever on a Touch ID
# prompt no human can answer — the one unattended hang in `make setup`. Secrets
# on that machine come from the offline cache via secrets-run, so skip outright.
_setup-op-token:
	@if [ "$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || true)" = "cache" ]; then \
		echo "  1Password CLI: skipped (cache backend — secrets resolve offline via secrets-run)"; \
	else \
		$(MAKE) --no-print-directory _setup-op-token-live; \
	fi

.PHONY: _setup-op-token-live
_setup-op-token-live:
	@echo "  1Password CLI (personal account: tkrumm)..."
	@if [ ! -S "$$HOME/.config/op/op-daemon.sock" ]; then \
		echo "    ✗ op daemon socket missing — is 1Password app running?"; \
		echo "      Start 1Password, then re-run: make setup"; \
		exit 1; \
	fi
	@echo "    · op-daemon.sock (ok)"
	@if bash $(DOTFILES_DIR)/scripts/lib/op-signed-in.sh tkrumm; then \
		echo "    · op session (ok, $$(op account get --account tkrumm --format=json 2>/dev/null | jq -r '.email // .name // "unknown"'))"; \
	else \
		echo "    Triggering Touch ID sign-in for tkrumm..."; \
		op vault list --account tkrumm >/dev/null 2>&1 || true; \
		if bash $(DOTFILES_DIR)/scripts/lib/op-signed-in.sh tkrumm; then \
			echo "    ✓ op session established"; \
		else \
			echo "    ✗ op sign-in failed — unlock the 1Password desktop app, then re-run"; \
		fi; \
	fi
	@echo "    · ANTHROPIC_API_KEY not exported (Claude Code uses subscription)"
	@#
	@# [SERVICE ACCOUNT — disabled]
	@# TOKEN=$$(security find-generic-password -a "$$USER" -s "op-service-account-token" -w 2>/dev/null); \
	@# KEY=$$(OP_SERVICE_ACCOUNT_TOKEN="$$TOKEN" op read "op://CLI/Anthropic/credential" 2>/dev/null); \
	@# security add-generic-password -U -a "$$USER" -s "anthropic-api-key" -w "$$KEY" -T /usr/bin/security

.PHONY: _setup-secrets
_setup-secrets:
	@echo "  Secrets (headless SOPS+age cache — tooling only, see $(SECRETS_PRIVATE_REPO))..."
	@mkdir -p "$(HOME)/.local/bin"
	@chmod +x $(DOTFILES_DIR)/scripts/secrets-run
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/secrets-run" \
		DST="$(HOME)/.local/bin/secrets-run"
	@mkdir -p "$(HOME)/.config/secrets"
	@if [ -f "$(HOME)/.config/secrets/backend" ]; then \
		echo "    · backend marker (ok, $$(cat $(HOME)/.config/secrets/backend))"; \
	else \
		echo "op" > "$(HOME)/.config/secrets/backend"; \
		echo "    ✓ backend marker written (default: op — run 'make secrets-backend-cache' on the mini)"; \
	fi
	@# The pre-commit gate itself: `varlock scan` refuses a commit that carries a
	@# plaintext secret into dotfiles-private. It lived only as a hand-written
	@# hook on the mini; converging it here is what makes it exist on a fresh
	@# checkout. Idempotent, and never overwrites a hook someone else wrote.
	@if command -v varlock >/dev/null 2>&1; then \
		varlock telemetry disable >/dev/null 2>&1 || true; \
		echo "    · varlock present (used only as the dotfiles-private pre-commit scan gate)"; \
		HOOK="$(SECRETS_PRIVATE_REPO)/.git/hooks/pre-commit"; \
		if [ -d "$(SECRETS_PRIVATE_REPO)/.git" ]; then \
			if [ -f "$$HOOK" ] && ! grep -q '^varlock scan' "$$HOOK"; then \
				echo "    ✗ $$HOOK exists without a varlock scan — add \`varlock scan\` to it by hand"; \
			elif [ -f "$$HOOK" ]; then \
				echo "    · dotfiles-private pre-commit varlock gate (ok)"; \
			else \
				printf '#!/bin/sh\nvarlock scan\n' > "$$HOOK" && chmod +x "$$HOOK" \
					&& echo "    ✓ dotfiles-private pre-commit varlock gate installed"; \
			fi; \
		else \
			echo "    · $(SECRETS_PRIVATE_REPO) not checked out — pre-commit varlock gate skipped"; \
		fi; \
	else \
		echo "    · varlock not installed (optional — only the pre-commit scan uses it)"; \
	fi

.PHONY: _setup-sdk-keys
_setup-sdk-keys:
	@echo "  API keys (1Password → Keychain cache)..."
	@if security find-generic-password -s claude-sdk-api-key -w >/dev/null 2>&1; then \
		echo "    · CLAUDE_SDK_API_KEY (ok)"; \
	else \
		KEY=$$(OP_ACCOUNT=tkrumm $(DOTFILES_DIR)/scripts/secrets-run read "op://common/anthropic/API_KEY" 2>/dev/null || echo ""); \
		if [ -n "$$KEY" ]; then \
			security add-generic-password -a "$$USER" -s claude-sdk-api-key -w "$$KEY" -T /usr/bin/security; \
			echo "    ✓ CLAUDE_SDK_API_KEY cached in Keychain"; \
		else \
			echo "    ✗ Could not read op://common/anthropic/API_KEY — skipping"; \
		fi; \
	fi
	@if security find-generic-password -s claude-sdk-base-url -w >/dev/null 2>&1; then \
		echo "    · CLAUDE_SDK_BASE_URL (ok)"; \
	else \
		URL=$$(OP_ACCOUNT=tkrumm $(DOTFILES_DIR)/scripts/secrets-run read "op://common/anthropic/BASE_URL" 2>/dev/null || echo ""); \
		if [ -n "$$URL" ]; then \
			security add-generic-password -a "$$USER" -s claude-sdk-base-url -w "$$URL" -T /usr/bin/security; \
			echo "    ✓ CLAUDE_SDK_BASE_URL cached in Keychain"; \
		else \
			echo "    ✗ Could not read op://common/anthropic/BASE_URL — skipping"; \
		fi; \
	fi

.PHONY: _setup-ssh
_setup-ssh:
	@echo "  SSH config (~/.ssh/config)..."
	@mkdir -p "$(HOME)/.ssh"
	@chmod 700 "$(HOME)/.ssh"
	@# ControlMaster socket dir (ssh will not create it; connections fail without it).
	@mkdir -p "$(HOME)/.ssh/cm"
	@chmod 700 "$(HOME)/.ssh/cm"
	@# No rendering and no secrets: every Host is a MagicDNS short name, so this
	@# is a plain install that works identically headless. (Not a symlink —
	@# colima appends its Include to this file and must not write into the repo.)
	@install -m 600 "$(DOTFILES_DIR)/config/ssh_config" "$(HOME)/.ssh/config"
	@echo "    ✓ ~/.ssh/config written (mini, iumac, homelab, vps — all MagicDNS)"
	@# colima injects its own Include into ~/.ssh/config on `colima start`; the
	@# render above would drop it (docker-over-ssh then breaks until next start).
	@if [ -f "$(HOME)/.colima/ssh_config" ] && ! grep -q '\.colima/ssh_config' "$(HOME)/.ssh/config" 2>/dev/null; then \
		printf '\nInclude %s/.colima/ssh_config\n' "$(HOME)" >> "$(HOME)/.ssh/config"; \
		echo "    ✓ colima Include re-appended"; \
	fi

.PHONY: _setup-tinycast tinycast-export tinycast-apply tinycast-check
# Tinycast (the launcher) keeps its settings in the com.abueammar.tinycast defaults
# domain; config/tinycast/defaults.json tracks it as readable JSON (hotkeys and
# custom commands are JSON-in-plist, decoded by the script). Like a rewritten-in-place config,
# the live domain wins on divergence: setup applies only on a fresh install.
_setup-tinycast:
	@echo "  Tinycast (launcher settings)..."
	@# The mini gets the cask from the shared Brewfile but has no one at the
	@# keyboard — never launch a clipboard-history daemon there.
	@if [ "$(SECRETS_BACKEND)" = "cache" ]; then \
		echo "    - dev host (cache backend), skipping"; \
	else \
		python3 "$(DOTFILES_DIR)/scripts/tinycast-config.py" setup; \
	fi
tinycast-export:
	@python3 "$(DOTFILES_DIR)/scripts/tinycast-config.py" export
tinycast-apply:
	@python3 "$(DOTFILES_DIR)/scripts/tinycast-config.py" apply
tinycast-check:
	@python3 "$(DOTFILES_DIR)/scripts/tinycast-config.py" check

.PHONY: _setup-appearance-sync
# com.jkrumm.appearance-sync: pushes every macOS appearance change into the Claude Code
# and OpenCode sessions (apps with no system-appearance support). Client-side only —
# skipped on the mini.
_setup-appearance-sync:
	@echo "  Appearance sync (light/dark)..."
	@if [ "$(SECRETS_BACKEND)" = "cache" ]; then \
		echo "    - dev host (cache backend), skipping"; \
	else \
		mkdir -p "$(LAUNCHAGENTS)"; \
		$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.appearance-sync" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	fi

.PHONY: authorized-keys authorized-keys-rollback remote-access _setup-remote-access
# Installs trusted public keys into ~/.ssh/authorized_keys through
# scripts/authorized-keys-sync.sh: each source key REPLACES any target line with
# the same key blob (not append-if-missing), so a key whose options changed
# never leaves its older, broader line behind. Unrelated lines are kept. The
# new file is validated with ssh-keygen before an atomic move, the previous one
# is kept as ~/.ssh/authorized_keys.bak-<timestamp> (newest 5), and
# `make authorized-keys-rollback` restores the newest. Deliberately NOT sudo and
# touches nothing else — no sshd config, no Screen Sharing toggle — so it is
# safe to run standalone on a machine that only needs a key, where the rest of
# `remote-access`'s sudo/sharing side effects are unwanted. `remote-access`
# below calls this instead of duplicating the install logic.
#
# THREE FILES, HOST-SCOPED. config/ssh/authorized_keys installs everywhere,
# always. config/ssh/authorized_keys.mini — the MacBook's OUTBOUND key into the
# mini — is the mirror image: installed only on the mini (backend marker ==
# cache), never on the MacBook that holds its private half. config/ssh/authorized_keys.iumac — the mini's OUTBOUND key into the
# MacBook — installs only on a present-human machine (backend marker != cache,
# the same "am I the mini" discriminator git-headless/opbackup-setup already
# use). That key must never land in the mini's OWN authorized_keys: the mini
# holds the matching private key on disk, so installing the public half there
# too would let it authenticate to itself, turning an outbound-only credential
# into a standing inbound one on the machine most likely to be compromised
# first (see config/ssh/authorized_keys.iumac's header and
# dotfiles-private/docs/access-model.md).
#
# The .iumac key is a FORCED-COMMAND key: `command="... iumac-gate.sh"` sends
# every connection to the dispatcher in scripts/iumac-gate.sh: a known verb runs
# its fixed action, anything else runs in the login shell (pty and forwarding
# allowed). After installing it the recipe self-tests the exact path the key line
# names (~/SourceRoot/dotfiles/scripts/iumac-gate.sh; tests override it with
# IUMAC_GATE_SELFTEST_PATH): `true` must exit 0, `id -un` must print the user.
# On failure it undoes exactly what THIS run did, read from
# AUTHORIZED_KEYS_SYNC_RESULT: restore the backup it made, remove the file it
# created, or leave an already-installed file alone and fail.
#
# The sync recognises a bare `ssh-...` line OR an authorized_keys
# OPTIONS-prefixed line (`restrict,command=... ssh-ed25519 ...`,
# `no-agent-forwarding ssh-ed25519 ...`, `from="..." ssh-ed25519 ...`) — a plain
# `^ssh-` anchor silently drops any key carrying options.
authorized-keys:
	@mkdir -p "$(HOME)/.ssh"; chmod 700 "$(HOME)/.ssh"
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	SOURCES="$(DOTFILES_DIR)/config/ssh/authorized_keys"; \
	IUMAC=0; \
	if [ "$$BACKEND" = "cache" ]; then \
		SOURCES="$$SOURCES $(DOTFILES_DIR)/config/ssh/authorized_keys.mini"; \
		echo "    · authorized_keys.iumac skipped — this is the mini (backend=cache); that key is the mini's own OUTBOUND credential and must never also be an inbound one here"; \
	else \
		echo "    · authorized_keys.mini skipped — this is a present-human machine (backend!=cache); that key is the MacBook's own OUTBOUND credential and must never also be an inbound one here"; \
		SOURCES="$$SOURCES $(DOTFILES_DIR)/config/ssh/authorized_keys.iumac"; \
		IUMAC=1; \
	fi; \
	RESULT=$$(mktemp); trap 'rm -f "$$RESULT"' EXIT; \
	AUTHORIZED_KEYS_SYNC_RESULT="$$RESULT" $(DOTFILES_DIR)/scripts/authorized-keys-sync.sh "$(HOME)/.ssh/authorized_keys" $$SOURCES || exit 1; \
	if [ "$$IUMAC" = 1 ]; then \
		GATE="$${IUMAC_GATE_SELFTEST_PATH:-$$HOME/SourceRoot/dotfiles/scripts/iumac-gate.sh}"; \
		SSH_ORIGINAL_COMMAND=true /bin/bash "$$GATE" >/dev/null 2>&1; OKRC=$$?; \
		IDOUT=$$(SSH_ORIGINAL_COMMAND='id -un' /bin/bash "$$GATE" </dev/null 2>/dev/null); IDRC=$$?; \
		if [ "$$OKRC" != 0 ] || [ "$$IDRC" != 0 ] || [ "$$(printf '%s\n' "$$IDOUT" | tail -n 1)" != "$$(id -un)" ]; then \
			echo "    ✗ iumac gate self-test failed at $$GATE (true -> $$OKRC, id -un -> $$IDRC): the key line names that exact path, so run this from / pull ~/SourceRoot/dotfiles first"; \
			read -r KIND ARG < "$$RESULT"; \
			case "$$KIND" in \
				backup) $(DOTFILES_DIR)/scripts/authorized-keys-sync.sh --rollback-to "$$ARG" "$(HOME)/.ssh/authorized_keys"; echo "    ↳ authorized_keys rolled back to the backup this run made" ;; \
				created) rm -f "$(HOME)/.ssh/authorized_keys"; echo "    ↳ authorized_keys did not exist before this run; removed the new file" ;; \
				*) echo "    ↳ authorized_keys was already in place before this run; left as is (nothing to roll back)" ;; \
			esac; \
			exit 1; \
		fi; \
		echo "    ✓ iumac gate self-test (true exits 0, id -un prints the user)"; \
	fi
	@echo "    ✓ authorized_keys ($$(grep -cE '^(ssh-|restrict|command=|no-|from=)' "$(HOME)/.ssh/authorized_keys" 2>/dev/null) trusted key(s))"

# Restores the newest ~/.ssh/authorized_keys.bak-* (the replaced file is kept
# as authorized_keys.pre-rollback). Exit 1 when there is no backup.
authorized-keys-rollback:
	@$(DOTFILES_DIR)/scripts/authorized-keys-sync.sh --rollback "$(HOME)/.ssh/authorized_keys"

# Opt-in per machine — NOT in the default `setup` chain, because enabling an SSH
# server is a deliberate per-host decision. Run `make remote-access` on a Mac you
# want to control remotely (over Tailscale): installs trusted keys + key-only
# sshd hardening; the Remote Login / Screen Sharing toggles are best-effort
# (TCC/SIP usually require System Settings) and reachability is Tailscale-only.
remote-access: _setup-remote-access
_setup-remote-access:
	@echo "  Remote access (SSH + Screen Sharing over Tailscale)..."
	@$(MAKE) --no-print-directory authorized-keys
	@# Key-only sshd hardening — only with at least one trusted key (avoid lockout).
	@if ! grep -qE '^(ssh-|restrict|command=|no-|from=)' "$(HOME)/.ssh/authorized_keys" 2>/dev/null; then \
		echo "    ! sshd hardening skipped — no trusted keys (would lock out SSH)"; \
	else \
		DROPIN=/etc/ssh/sshd_config.d/200-hardening.conf; \
		TMP=$$(mktemp); sed "s/__SSH_USER__/$$(id -un)/" \
			"$(DOTFILES_DIR)/config/sshd/200-hardening.conf.template" > "$$TMP"; \
		if sudo cmp -s "$$TMP" "$$DROPIN" 2>/dev/null; then \
			echo "    · sshd hardening drop-in (ok)"; \
		else \
			sudo cp "$$TMP" "$$DROPIN" && sudo chown root:wheel "$$DROPIN" && sudo chmod 644 "$$DROPIN" \
				&& echo "    ✓ sshd hardening installed (key-only, AllowUsers $$(id -un))" \
				|| echo "    ✗ sshd hardening failed"; \
		fi; \
		rm -f "$$TMP"; \
	fi
	@# Toggles: TCC/SIP usually block enabling these from a CLI — best-effort, else manual.
	@sudo launchctl enable system/com.apple.screensharing >/dev/null 2>&1 || true
	@sudo systemsetup -setremotelogin on >/dev/null 2>&1 || true
	@echo "    ↳ Verify: System Settings → General → Sharing → Remote Login ON, Screen"
	@echo "      Sharing ON, 'Allow access for' = your user only, VNC password OFF."
	@echo "    ↳ Reachable only via Tailscale (tag:mac ACL). Ensure NO router WAN"
	@echo "      port-forward exists for 22/5900."

.PHONY: tailnet-sshd-setup tailnet-sshd-status tailnet-sshd-teardown
# Userland sshd on the tailnet interface (:2222) that BYPASSES the MDM-managed
# macOS Remote Login SACL. IT pins com.apple.access_ssh to `IT-Admin` and
# re-drops johannes.krumm on every MDM check-in, so the mini's inbound ssh into
# iumac (:22) authenticates the key then closes the session with no log line.
# Apple's sshd enforces the SACL via pam_sacl.so under `UsePAM yes`; this one
# runs `UsePAM no`, pubkey-only, as the login user in the GUI session, so the
# group is never consulted (see tailnet-sshd/sshd_config.template).
#
# Opt-in per host (like remote-access/git-headless/batt-setup), MacBook-only: on
# the mini (backend=cache) there is no such MDM and Tailscale SSH already serves
# inbound. Needs the tcp:2222 grant in dotfiles-private/tailscale-acl.jsonc
# (tag:mac -> tag:mac) pushed, or the connection times out with nothing logged.
tailnet-sshd-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" = "cache" ]; then \
		echo "  tailnet-sshd: backend is 'cache' (the mini) — not applicable, skipping."; exit 0; fi; \
	echo "  Userland tailnet sshd (:2222, MDM SACL bypass)..."; \
	$(MAKE) --no-print-directory authorized-keys || exit 1; \
	if ! grep -qE '^(ssh-|restrict|command=|no-|from=)' "$(HOME)/.ssh/authorized_keys" 2>/dev/null; then \
		echo "    ! aborted — no trusted keys in ~/.ssh/authorized_keys (nothing could connect)"; exit 1; fi; \
	chmod 700 "$(HOME)/.ssh" 2>/dev/null || true; \
	mkdir -p "$(LAUNCHAGENTS)" || exit 1; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.tailnet-sshd" PLIST_DIR="$(DOTFILES_DIR)/tailnet-sshd" || exit 1; \
	sleep 2; \
	$(MAKE) --no-print-directory tailnet-sshd-status || exit 1; \
	echo "    ↳ ACL: ensure tcp:2222 is in the tag:mac->tag:mac grant"; \
	echo "      (dotfiles-private/tailscale-acl.jsonc → make tailscale-acl-push)"; \
	echo "    ↳ From the mini: ssh -p 2222 iumac (config/ssh_config pins Port 2222)"
tailnet-sshd-status:
	@if netstat -an 2>/dev/null | grep -q '127.0.0.1\.2222 .*LISTEN'; then \
		echo "    ✓ sshd listening on 127.0.0.1:2222 (loopback — invisible to corp LAN)"; \
	else \
		echo "    ✗ sshd NOT on 127.0.0.1:2222 — see ~/Library/Logs/tailnet-sshd.err"; \
	fi
	@if /Applications/Tailscale.app/Contents/MacOS/Tailscale serve status 2>/dev/null | grep -q '127.0.0.1:2222'; then \
		echo "    ✓ tailnet door: serve tcp:2222 -> 127.0.0.1:2222 (ACL tag:mac->tag:mac)"; \
	else \
		echo "    ✗ tailnet door missing — 'tailscale serve --bg --tcp 2222 tcp://127.0.0.1:2222'"; \
	fi
tailnet-sshd-teardown:
	@DST="$(LAUNCHAGENTS)/com.jkrumm.tailnet-sshd.plist"; \
	launchctl unload "$$DST" 2>/dev/null || true; \
	rm -f "$$DST" && echo "  ✓ tailnet-sshd agent unloaded + removed" || true
	@/Applications/Tailscale.app/Contents/MacOS/Tailscale serve --tcp 2222 off 2>/dev/null \
		&& echo "  ✓ serve door tcp:2222 removed" || echo "  · no serve door to remove"
	@echo "  · host key + rendered config kept in ~/.config/tailnet-sshd (rm -rf to purge)"

.PHONY: git-headless _setup-git-headless
# Headless GitHub *and GitLab* pushes for the Mac mini — opt-in, NOT in the
# default `setup` chain (mirrors remote-access/batt-setup: a deliberate per-host
# call). The mini can't use the 1Password SSH agent (the biometric prompt hangs
# with no human), so git talks to both forges over HTTPS: this writes
# ~/.gitconfig-headless (machine-local, never symlinked) rewriting git@<forge>:
# remotes to https://<forge>/ and pointing the credential helper at the secrets
# cache. config/gitconfig includes it unconditionally (a no-op wherever the file
# doesn't exist, i.e. every MacBook). homelab/VPS need nothing — Tailscale SSH
# is keyless and headless-safe already. Self-gates on the cache backend.
#
# GitLab was added 2026-08-04. It is the SAME failure as GitHub's, found the same
# way: every ~/IuRoot repo has a git@gitlab.com: remote, so `git fetch` on the
# mini died with `sign_and_send_pubkey: signing failed ... Permission denied
# (publickey)` — an SSH-shaped error whose actual cause is that the 1Password
# agent cannot serve a headless host. The fallback people reach for first,
# op://Private/feuer/gitlab-token, is a dead end twice over: it is seeded under
# the `careerpartner` account (so a bare `secrets-run read` reports "ref not in
# cache" against `tkrumm` and looks absent rather than misrouted), and the cached
# copy was expired anyway — `GET /api/v4/user` → 401 invalid_token. Hence a
# dedicated op://mini/gitlab/TOKEN in the same vault as the GitHub one, on the
# same rotation path (`make secrets-seed`).
#
# GitLab is a WARNING, not a hard failure: a missing GitLab token must not cost
# the mini its GitHub push path. That is safe to soften precisely because the
# seed fails closed on an unresolvable ref, so a genuinely missing 1P item breaks
# `make secrets-seed` loudly long before this probe would have.
#
# Credentials come from `secrets-run` (op://mini/github/token, declared in
# headless.refs), NOT the `gh` keyring. The keyring was the original design and
# failed in the worst way on 2026-07-26: the token expired, `gh auth
# git-credential get` returned 0 with an empty body, and git reported
# `could not read Username for 'https://github.com'` — which reads as a
# transport fault and cost a whole misdirected diagnosis. The cache has no
# session dependency (no keychain, no GUI login, no forwarded agent), so it
# resolves identically from a LaunchAgent, a `claude --bg` daemon that outlived
# its ssh connection, and an interactive shell. See
# scripts/git-credential-secrets-cache.
git-headless: _setup-git-headless
_setup-git-headless:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "  git-headless: backend is not 'cache' (present-human machine) — skipping."; \
		exit 0; \
	fi; \
	echo "  Headless GitHub + GitLab access (Mac mini only)..."; \
	HELPER="$(HOME)/.local/bin/git-credential-secrets-cache"; \
	GITLAB_REF="op://mini/gitlab/TOKEN"; \
	GITLAB_USER="oauth2"; \
	$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/git-credential-secrets-cache" \
		DST="$$HELPER"; \
	chmod +x "$(DOTFILES_DIR)/scripts/git-credential-secrets-cache"; \
	if ! printf 'protocol=https\nhost=github.com\n\n' | "$$HELPER" get 2>/dev/null | grep -q '^password=.'; then \
		echo "    ✗ helper cannot resolve op://mini/github/token from the cache."; \
		echo "      fix: make secrets-reseal-request   (one request for the refs the cache lacks; async, survives this"; \
		echo "      session), or run 'make secrets-seed-new' directly if the MacBook is at hand right now"; \
		echo "      (biometric). Then retry."; \
		exit 1; \
	fi; \
	echo "    ✓ credential helper resolves a GitHub token from the cache"; \
	GITCFG="$(HOME)/.gitconfig-headless"; \
	printf '[url "https://github.com/"]\n\tinsteadOf = git@github.com:\n\n[credential "https://github.com"]\n\thelper = \n\thelper = %s\n' "$$HELPER" > "$$GITCFG"; \
	if printf 'protocol=https\nhost=gitlab.com\n\n' \
		| GIT_CREDENTIAL_SECRETS_REF="$$GITLAB_REF" GIT_CREDENTIAL_SECRETS_USER="$$GITLAB_USER" "$$HELPER" get 2>/dev/null \
		| grep -q '^password=.'; then \
		printf '\n[url "https://gitlab.com/"]\n\tinsteadOf = git@gitlab.com:\n\n[credential "https://gitlab.com"]\n\thelper = \n\thelper = !GIT_CREDENTIAL_SECRETS_REF=%s GIT_CREDENTIAL_SECRETS_USER=%s %s\n' \
			"$$GITLAB_REF" "$$GITLAB_USER" "$$HELPER" >> "$$GITCFG"; \
		echo "    ✓ credential helper resolves a GitLab token from the cache"; \
	else \
		echo "    ! helper cannot resolve $$GITLAB_REF — GitLab stanza NOT written."; \
		echo "      GitHub still works. To fix: ensure the 1P item exists, that"; \
		echo "      $$GITLAB_REF is listed in dotfiles-private/headless.refs, then"; \
		echo "      make secrets-reseal-request   (async), or run 'make secrets-seed-new' from the MacBook"; \
		echo "      directly if present (biometric), and retry."; \
	fi; \
	echo "    ✓ ~/.gitconfig-headless written — forges over HTTPS via the secrets cache"

.PHONY: check check-slow check-linux shellcheck-all verify logs deploy version

# The repo contract (docs/agents-md.md): check = all local validation, no side
# effects; verify = probe the live system; logs = bounded tail; deploy = converge.
# `make check` runs two lanes side by side (scripts/check-run.sh): CHECK_SERIAL CHECK_JOBS (default 4) at a time, each
# suite's output printed whole when it finishes, CHECK_SLOW all at once, replayed at the end, so wall time is the longer
# lane, not their sum (measured 2026-11-30 on an idle host, one suite at a time: serial ~340 s, slow lane ~185 s).
# CHECK_ALONE lists a suite that fails beside another and cannot be made hermetic: it runs one at a time once the
# serial pool has drained and CHECK_SLOW has finished. The first red suite ends the run and stops the rest; `make -k check`
# runs every selected suite and lists all the failures. A suite joins CHECK_SLOW when it runs past ~30 s; every one is hermetic
# (its own mktemp dir), which is what makes the parallel lane and the early stop safe. A later section adds its suite
# with `CHECK_SERIAL += <target>`.
CHECK_SERIAL := mini-registry-lint cli-refs-check architecture-check-test colima-mounts-test colima-dns-test colima-ondemand-test colima-mounts-check-test secrets-lint opbackup-seed-test brain-backup-test pg-process-type-test agent-refresh-test caddy-tailnet-test tailscale-serve-test rd-test log-rotate-test doctor-test fseventsd-watch-test sudoers-test spotlight-test disk-sweep-test disk-budget-test ui-sdk-watch-test presence-sync-test doctor-signals-test browser-reap-test opencode-agents-test claude-project-mcp-test herdr-glance-sync-test claude-account-sync-test herdr-app-keys-test lenses-test archify-test tcc-check-test bun-bin-test bun-move-test planned-restart-test host-waste-test host-churn-test vps-steps-trim-test steps-host-check-test github-config-test secrets-rotate-test secrets-seed-test secrets-reseal-request-test op-service-account-test opbackup-auto-test agent-note-test rollhook-test paper-link-test macbook-sync-test authorized-keys-sync-test deploy-guard-test colima-socket-test volume-gate-test cargo-target-seed-test check-run-test check-linux-test
CHECK_ALONE :=
CHECK_SLOW := devhost-heartbeat-test claude-launcher-test ext-mirror-test smb-keepalive-test jobs-test iumac-gate-test brew-upgrade-test storage-status-test human-queue-test drift-check-test
# GNU make's idiom for "was -k given": the single-letter flags are the first word of MAKEFLAGS.
CHECK_KEEP_GOING = $(findstring k,$(firstword -$(MAKEFLAGS)))
CHECK_JOBS ?= 4
# The Linux-safe suites: CI runs them as check-linux; `make check` runs them as the factory's step `linux` (scripts/check-linux.sh),
# where a step host takes the step, or as its own selection on the mini. LINUX_RUN is what that step runs.
LINUX_SUITES := shellcheck-all hooks-test context-load-check kuma-door-test swapout-rate-test brew-service-test caddy-registry-test backup-1password-test herdr-core-test hc-reap-test launchd-restarts-test
LINUX_RUN ?= $(LINUX_SUITES)

.PHONY: check check-slow check-run-test check-linux-test
check: ## All local validation: hermetic suites whose recorded inputs changed (ALL=1: every one; the live architecture-map probe runs in `make doctor` / `verify`)
	@log=$$(mktemp); \
	CHECK_ALL='$(ALL)' CHECK_ALWAYS='$(CHECK_ALWAYS)' CHECK_KEEP_GOING='$(CHECK_KEEP_GOING)' /bin/bash $(DOTFILES_DIR)/scripts/check-linux.sh "$(MAKE)" "$(LINUX_SUITES)" >"$$log" 2>&1 & lp=$$!; \
	CHECK_ALL='$(ALL)' CHECK_ALWAYS='$(CHECK_ALWAYS)' CHECK_KEEP_GOING='$(CHECK_KEEP_GOING)' CHECK_JOBS='$(CHECK_JOBS)' /bin/bash $(DOTFILES_DIR)/scripts/check-run.sh "$(MAKE)" "$(CHECK_SERIAL)" "$(CHECK_SLOW)" "$(CHECK_ALONE)"; mrc=$$?; \
	wait $$lp; lrc=$$?; cat "$$log"; rm -f "$$log"; \
	[ $$mrc -eq 0 ] && [ $$lrc -eq 0 ]

check-slow: ## The CHECK_SLOW suites in parallel (wall time = the longest one), every failure listed
	@CHECK_ALL='$(ALL)' CHECK_KEEP_GOING=1 /bin/bash $(DOTFILES_DIR)/scripts/check-run.sh "$(MAKE)" "" "$(CHECK_SLOW)"

# Suites that read outside this repo (other repos' registries, the installed CLIs) or walk it through git's index:
# no record of their reads can say they are unchanged.
CHECK_ALWAYS := cli-refs-check mini-registry-lint context-load-check

.PHONY: check-suites check-record check-select-test makefile-readers-test check-record-setup check-record-teardown
check-suites: ## Every suite of `make check`, one line (scripts/check-select.py reads it)
	@echo $(CHECK_SERIAL) $(CHECK_SLOW) $(CHECK_ALONE) $(LINUX_SUITES)

check-record: ## Every suite one at a time in a private clone of HEAD: record what each reads, stamp the green ones (SUITES="a b" for some; ~20 min)
	@/usr/bin/nice -n 10 python3 -I $(DOTFILES_DIR)/scripts/check-select.py record --root $(DOTFILES_DIR) $(SUITES)

check-select-test: ## Hermetic suite for scripts/check-select.py (a temp repo, fake suites)
	@python3 -B $(DOTFILES_DIR)/scripts/check-select.test.py

makefile-readers-test: ## Every suite that reads this Makefile as data is on check-select.py's whole-file list
	@python3 -B $(DOTFILES_DIR)/scripts/makefile-readers.test.py

CHECK_SERIAL += check-select-test makefile-readers-test

check-record-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — check-record skipped"; exit 0; fi; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.check-record" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ nightly at 02:30 → every check suite, recorded; one signal when one is red; log: ~/Library/Logs/check-record.log"
check-record-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.check-record.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.check-record.json"; \
	echo "  ✓ check-record torn down (unloaded, plist and jobrun state removed)"

check-run-test: ## Hermetic suite for check-run.sh (the lanes of `make check`)
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/check-run.sh $(DOTFILES_DIR)/scripts/check-run.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/check-run.test.sh

check-linux-test: ## Hermetic suite for check-linux.sh (where the Linux step runs)
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/check-linux.sh $(DOTFILES_DIR)/scripts/check-linux.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/check-linux.test.sh
#
# The Linux-safe subset, run by .github/workflows/check.yml on a hosted ubuntu-latest runner (the repo is
# public). Everything here is hermetic and free of macOS-only tools; the rest stays in `check`.
check-linux: $(LINUX_SUITES) ## Linux-safe subset of `check` (CI)

.PHONY: check-linux-step
check-linux-step: ## The Linux suites named in LINUX_RUN, in order: the factory's step `linux` (scripts/check-linux.sh; project.yaml steps.linux)
	@rc=0; for t in $(LINUX_RUN); do $(MAKE) --no-print-directory $$t || { rc=$$?; [ -z "$(CHECK_KEEP_GOING)" ] && exit $$rc; }; done; exit $$rc

shellcheck-all: ## shellcheck -S warning over every tracked bash script (zsh scripts excluded)
	@command -v shellcheck >/dev/null 2>&1 || { echo "  ✗ shellcheck not installed — run 'brew bundle'"; exit 1; }
	@cd $(DOTFILES_DIR) && git ls-files '*.sh' | while read -r f; do head -n1 "$$f" | grep -q zsh || echo "$$f"; done | xargs shellcheck -S warning
	@echo "  ✓ shellcheck clean (every tracked bash script)"

version: ## Print the deployed commit sha: the mini runs this checkout, so its HEAD (the factory checks a shipped commit against it)
	@git -C "$(DOTFILES_DIR)" rev-parse HEAD

verify: ## Probe the live system: doctor graded for a change to this repo — host conditions and other leads' drift are WARN (`make doctor` fails them)
	@bash $(DOTFILES_DIR)/scripts/doctor.sh --verify

logs: ## Bounded tail of the dotfiles-owned agent logs, then exit
	@for f in $(HOME)/Library/Logs/devhost-health.log; do \
		[ -f "$$f" ] && { echo "== $$f"; tail -n 40 "$$f"; } || true; \
	done

deploy: ## Converge this machine onto the tracked config (wraps setup; nothing to ship); refuses inside a linked worktree
	@bash $(DOTFILES_DIR)/scripts/deploy-guard.sh $(DOTFILES_DIR)
	@$(MAKE) --no-print-directory setup

.PHONY: host-ready
host-ready: ## Read-only, sub-second: a launchd-born herdr-core answers (the one prerequisite of a lead; the factory's admission gate, project.yaml `doctor`)
	@bash $(DOTFILES_DIR)/scripts/lib/core-up.sh

.PHONY: doctor
doctor: ## Read-only health of this machine (+ the mini when run from the MacBook)
	@bash $(DOTFILES_DIR)/scripts/doctor.sh

# The mini's service registry (config/mini/services.yaml + a mini-services.yaml at any repo's root):
# every service with its tier, budget and start/stop verbs. docs/mini-registry.md.
.PHONY: mini-ps mini-prune mini-up mini-down mini-profile mini-registry-lint
mini-ps: ## Every service on the mini: tier, state, footprint against budget, drift (FORMAT=json for the apps page)
	@bun $(DOTFILES_DIR)/scripts/mini-registry.ts ps $(if $(FORMAT),--format $(FORMAT))

mini-prune: ## Leftovers the registry flags: the plist of a disabled job, a stopped container no row names (lists; ARGS=--apply removes)
	@bun $(DOTFILES_DIR)/scripts/mini-registry.ts prune $(ARGS)

mini-registry-lint: ## This repo's host registry file against every repo's mini-services.yaml (static: a clash fails before the merge)
	@bun $(DOTFILES_DIR)/scripts/mini-registry.ts lint --host --file $(DOTFILES_DIR)/config/mini/services.yaml

mini-up: ## Start a registered service, what it needs first (NAME=<service>)
	@[ -n "$(NAME)" ] || { echo "usage: make mini-up NAME=<service>  (names: make mini-ps)"; exit 2; }
	@bun $(DOTFILES_DIR)/scripts/mini-registry.ts up "$(NAME)"

mini-down: ## Stop a registered service (NAME=<service>; a core service needs FORCE=1)
	@[ -n "$(NAME)" ] || { echo "usage: make mini-down NAME=<service> [FORCE=1]"; exit 2; }
	@bun $(DOTFILES_DIR)/scripts/mini-registry.ts down "$(NAME)" $(if $(filter 1,$(FORCE)),--force)

mini-profile: ## Start or stop every manual service of a profile (NAME=work|dev-db UP=1|0)
	@[ -n "$(NAME)" ] && { [ "$(UP)" = 1 ] || [ "$(UP)" = 0 ]; } || { echo "usage: make mini-profile NAME=<work|dev-db> UP=1|0"; exit 2; }
	@bun $(DOTFILES_DIR)/scripts/mini-registry.ts profile "$(NAME)" $(if $(filter 1,$(UP)),--up,--down)

.PHONY: caddy-tailnet
# Expose dev servers over the tailnet via Caddy. Runs ON the dev host (the mini).
# Opt-in per machine and NOT in the default `setup` chain — only one machine is
# the dev host, and the generated include names that machine's MagicDNS name and
# Tailscale IP, which is why it stays untracked and machine-local.
#
# The app list is the tracked config/Caddyfile: every `<name>.test` block gets a
# clean https://<name>.$DEV_DOMAIN door automatically. ~/.config/caddy-tailnet.ports
# is opt-OUT only (exclude), not a second list.
caddy-tailnet:
	@bash $(DOTFILES_DIR)/scripts/caddy-tailnet.sh

.PHONY: caddy-dns-build
# Build Caddy with the Cloudflare DNS module and install it over Homebrew's
# binary. Stock Homebrew Caddy ships ZERO DNS provider modules
# (`caddy list-modules | grep dns.providers` is empty), so DNS-01 — which the
# clean https://<app>.$DEV_DOMAIN door in scripts/caddy-tailnet.sh needs for
# its wildcard cert — is impossible with the stock binary. xcaddy is not in
# Homebrew, so it's installed straight from source via `go install`, pinned
# above.
#
# Dev-host only: the mini is the only machine
# that runs the tailnet Caddyfile include this unlocks.
#
# Deliberately targets the SAME Caddy version already installed (read live
# from `caddy version`) — this is a module addition, not a silent upgrade.
#
# THE TRAP, and the whole reason devhost-health-check.sh asserts the module
# is present on every run: a later `brew upgrade caddy` silently REVERTS this
# binary back to the stock one. The module just vanishes — nothing errors —
# until the wildcard cert fails to renew ~60 days out. Re-running this target
# is the fix after any caddy upgrade.
#
# The whole recipe is ONE continued shell line, deliberately. `exit 0` in a
# make recipe ends only that line's shell — make happily runs the next one — so
# a dev-host gate written as its own line does not actually gate anything.
# Chaining everything after the gate with `; \` is what makes the
# skip real, which matters here: the tail of this target
# is a Go toolchain install, a multi-minute compile, and three sudo calls.
#
# Related, and the reason the restart failure is spelled out inline instead of
# delegating to _daemon-running-or-fail: make EXECUTES any recipe line
# containing `$(MAKE)` even under `make -n`. With the whole target on one line,
# a `make -n caddy-dns-build` "dry run" would compile and sudo-install for
# real. Keep `$(MAKE)` out of this recipe.
#
# Sudo is primed INSIDE the recipe, first thing, and that placement is load-
# bearing in two ways. Priming it outside — the documented
# `op read … | ssh mini "sudo -S -v && make …"` shape — does NOT work here:
# with no TTY, sudo's credential timestamp is scoped to the parent PID, and
# make's recipe shell is a different process than the shell that ran `sudo -v`.
# The later `sudo cp` / `sudo install` then find no cached credential, have no
# TTY to prompt on, and fail — AFTER a four-minute compile has already run.
# Hence: prime here (all sudo calls in this recipe share one parent shell,
# because the whole recipe is one line), and prime BEFORE the build so a
# missing credential costs a second rather than a compile. `[ -t 0 ]` picks
# between an interactive prompt (`ssh -t`) and reading the password from a
# pipe, so both invocation styles work.
caddy-dns-build:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — caddy-dns-build skipped"; \
		exit 0; \
	fi; \
	command -v go >/dev/null 2>&1 || { echo "  ✗ go not installed — run: brew bundle install"; exit 1; }; \
	command -v caddy >/dev/null 2>&1 || { echo "  ✗ caddy not installed — run: brew bundle install"; exit 1; }; \
	if [ -t 0 ]; then sudo -v; else sudo -S -v 2>/dev/null; fi \
		|| { echo "  ✗ sudo required. Either:"; \
		     echo "      ssh -t mini 'cd ~/SourceRoot/dotfiles && make caddy-dns-build'   # type the password"; \
		     echo "      op read \"op://Private/mac-mini-server/password\" --account tkrumm | ssh mini 'cd ~/SourceRoot/dotfiles && make caddy-dns-build'"; \
		     exit 1; }; \
	CADDY_BIN="$(BREW_PREFIX)/opt/caddy/bin/caddy"; \
	CADDY_VER=$$(caddy version 2>/dev/null | awk '{print $$1}'); \
	[ -n "$$CADDY_VER" ] || { echo "  ✗ could not read 'caddy version'"; exit 1; }; \
	GOBIN_DIR=$$(go env GOPATH)/bin; \
	XCADDY="$$GOBIN_DIR/xcaddy"; \
	if [ -x "$$XCADDY" ] && [ "$$("$$XCADDY" version 2>/dev/null | awk '{print $$1}')" = "$(XCADDY_VERSION)" ]; then \
		echo "    ✓ xcaddy $(XCADDY_VERSION) installed"; \
	else \
		echo "    → installing xcaddy $(XCADDY_VERSION) into $$GOBIN_DIR"; \
		go install github.com/caddyserver/xcaddy/cmd/xcaddy@$(XCADDY_VERSION) \
			&& echo "    ✓ xcaddy $(XCADDY_VERSION) installed" \
			|| { echo "  ✗ go install xcaddy failed"; exit 1; }; \
	fi; \
	echo "    → building caddy $$CADDY_VER + $(CADDY_DNS_MODULE)@$(CADDY_DNS_MODULE_VERSION) (this takes a minute)"; \
	TMP_BIN=$$(mktemp -t caddy-xcaddy); \
	"$$XCADDY" build "$$CADDY_VER" \
		--with $(CADDY_DNS_MODULE)@$(CADDY_DNS_MODULE_VERSION) \
		--output "$$TMP_BIN" \
		|| { echo "  ✗ xcaddy build failed"; rm -f "$$TMP_BIN"; exit 1; }; \
	"$$TMP_BIN" list-modules 2>/dev/null | grep -q dns.providers.cloudflare \
		|| { echo "  ✗ built binary is missing dns.providers.cloudflare — refusing to install it"; rm -f "$$TMP_BIN"; exit 1; }; \
	BUILT_VER=$$("$$TMP_BIN" version 2>/dev/null | awk '{print $$1}'); \
	[ "$$BUILT_VER" = "$$CADDY_VER" ] \
		|| { echo "  ✗ built $$BUILT_VER, expected $$CADDY_VER — refusing to install a version mismatch"; rm -f "$$TMP_BIN"; exit 1; }; \
	BACKUP="$$CADDY_BIN.orig-brew"; \
	if [ ! -f "$$BACKUP" ]; then \
		sudo cp -p "$$CADDY_BIN" "$$BACKUP" && echo "    ✓ backed up stock binary → $$BACKUP"; \
	else \
		echo "    · stock backup already exists at $$BACKUP"; \
	fi; \
	sudo install -m 555 -o root -g admin "$$TMP_BIN" "$$CADDY_BIN" \
		&& echo "    ✓ installed custom caddy over $$CADDY_BIN" \
		|| { echo "  ✗ install failed"; rm -f "$$TMP_BIN"; exit 1; }; \
	rm -f "$$TMP_BIN"; \
	caddy list-modules 2>/dev/null | grep -q dns.providers.cloudflare \
		&& echo "    ✓ dns.providers.cloudflare present" \
		|| { echo "  ✗ live 'caddy' still missing dns.providers.cloudflare after install"; exit 1; }; \
	LIVE_VER=$$(caddy version 2>/dev/null | awk '{print $$1}'); \
	[ "$$LIVE_VER" = "$$CADDY_VER" ] \
		&& echo "    ✓ caddy version unchanged ($$LIVE_VER)" \
		|| { echo "  ✗ caddy version changed: $$CADDY_VER → $$LIVE_VER"; exit 1; }; \
	go clean -modcache >/dev/null 2>&1 && echo "    ✓ go module cache cleared (xcaddy's download-only cache; ~/go stays under its disk cap)" || echo "    · go clean -modcache failed (non-fatal; the disk sweep's pkg-caches step clears it)"; \
	sudo brew services restart caddy >/dev/null 2>&1 \
		&& echo "    ✓ caddy service restarted with the new binary" \
		|| { echo "  ✗ caddy service restart failed — the new binary is installed but the running process is still the old one. Fix: sudo brew services restart caddy"; exit 1; }

.PHONY: batt-setup batt-limit batt-status
# MacBook-only battery charge limiter (https://github.com/charlie0129/batt).
# The binary ships via the Brewfile (harmless on a battery-less Mac like the
# mini); the root LaunchDaemon + charge cap are opt-in per machine and gated
# below on the machine actually having an internal battery. The daemon runs with
# --always-allow-non-root-access, so `batt limit` needs no sudo after setup.
# Default cap 80% (long-term battery health); LIMIT=100 lifts it for a full
# charge (e.g. before travel): `make batt-limit LIMIT=100`. Add DAYS=N to also
# pause the daily 09:00 reset-to-80% for N days (com.jkrumm.batt-reset checks
# ~/.config/batt/pause-until via battery/batt-reset.sh); omit DAYS to clear
# any existing pause, resuming normal daily governance.
# batt is keg-only (not symlinked into bin), so call it via its opt path.
LIMIT ?= 80
DAYS ?=
BATT := $(BREW_PREFIX)/opt/batt/bin/batt
BATT_PAUSE_FILE := $(HOME)/.config/batt/pause-until
batt-setup:
	@if ! pmset -g batt | grep -q InternalBattery; then \
		echo "  batt: no internal battery (not a MacBook) — skipping."; exit 0; fi; \
	[ -x "$(BATT)" ] || { echo "  batt missing — run 'make setup' (Brewfile installs it)"; exit 1; }; \
	echo "  Battery charge limiter (batt)..."; \
	sudo brew services start batt >/dev/null 2>&1 || true; \
	sleep 1; \
	$(BATT) limit $(LIMIT) >/dev/null 2>&1 \
		|| { echo "    ✗ failed to set limit — check the daemon ($$(brew --prefix)/var/log/batt.log)"; exit 1; }; \
	echo "    ✓ daemon running, charge limit set to $(LIMIT)%"; \
	: "Daily reset agent: any boost (e.g. 100% via Tinycast) expires next morning (09:00 → 80%)."; \
	mkdir -p "$(LAUNCHAGENTS)" || exit 1; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.batt-reset" PLIST_DIR="$(DOTFILES_DIR)/battery" || exit 1
	@# Launcher control: the Battery command of the tinycast-extensions repo,
	@# which runs launcher/battery-limit.sh. Nothing to link.
batt-limit:
	@if ! pmset -g batt | grep -q InternalBattery; then \
		echo "  batt: no internal battery — nothing to do."; exit 0; fi; \
	$(BATT) limit $(LIMIT) >/dev/null 2>&1 \
		|| { echo "  ✗ daemon not running — run 'make batt-setup' first"; exit 1; }; \
	echo "  ✓ charge limit set to $(LIMIT)%"; \
	if [ -n "$(DAYS)" ]; then \
		mkdir -p "$$(dirname "$(BATT_PAUSE_FILE)")" || exit 1; \
		UNTIL=$$(date -v+$(DAYS)d +%s) || exit 1; \
		echo "$$UNTIL" > "$(BATT_PAUSE_FILE)" || exit 1; \
		echo "  ✓ daily 09:00 auto-reset paused until $$(date -r $$UNTIL '+%a %b %d')"; \
	else \
		rm -f "$(BATT_PAUSE_FILE)" || exit 1; \
	fi
batt-status:
	@$(BATT) status 2>/dev/null || echo "  batt daemon not running — run 'make batt-setup'"
	@if [ -f "$(BATT_PAUSE_FILE)" ]; then \
		UNTIL=$$(cat "$(BATT_PAUSE_FILE)"); \
		if [ -n "$$UNTIL" ] && [ "$$(date +%s)" -lt "$$UNTIL" ]; then \
			echo "  ⏸ auto-reset paused until $$(date -r $$UNTIL '+%a %b %d, %H:%M')"; \
		fi; \
	fi

# LibreGet (MacBook, cask openselena/tap/libreget): its download settings are data in dotfiles-private
# (libreget/download.json); scripts/libreget-settings.sh merges only those keys into the app's settings file.
# Standalone on purpose: not in setup, which would undo in-app changes on every run.
.PHONY: libreget-settings
libreget-settings: ## MacBook only: merge the LibreGet download settings from dotfiles-private into the app (quits and relaunches it)
	@if [ "$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || true)" = "cache" ]; then \
		echo "  ✗ libreget-settings refused: LibreGet is MacBook-only (this is the mini)"; exit 1; fi
	@SECRETS_PRIVATE_REPO="$(SECRETS_PRIVATE_REPO)" bash $(DOTFILES_DIR)/scripts/libreget-settings.sh

# Runner mode (MacBook): stays awake and offers factory step slots when switched on or at home on mains power.
# docs/macbook.md §Runner mode.
RUNNER_MODE_LABEL := com.jkrumm.runner-mode
.PHONY: runner-mode-setup runner-mode-teardown runner-mode-test
runner-mode-setup: ## MacBook only: link runner-mode and load its agent (skipped on the mini)
	@if [ "$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || true)" = "cache" ]; then \
		echo "    · runner-mode is MacBook-only — skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/runner-mode.sh"; \
	mkdir -p "$(HOME)/.local/bin" "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs" "$(HOME)/.factory-steps" || exit 1; \
	$(MAKE) --no-print-directory _link SRC="$(DOTFILES_DIR)/scripts/runner-mode.sh" DST="$(HOME)/.local/bin/runner-mode" || exit 1; \
	$(MAKE) --no-print-directory _render-plists PLISTS="$(RUNNER_MODE_LABEL)" || exit 1; \
	bash "$(DOTFILES_DIR)/scripts/agent-refresh.sh" "$(RUNNER_MODE_LABEL)" \
		"$(DOTFILES_DIR)/scripts/runner-mode.sh" || exit 1; \
	$(MAKE) --no-print-directory host-churn-setup || exit 1; \
	$(MAKE) --no-print-directory steps-host-check
runner-mode-teardown: ## MacBook only: unload the agent, remove the link and stop the steps VM
	@PLIST="$(LAUNCHAGENTS)/$(RUNNER_MODE_LABEL).plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(HOME)/.local/bin/runner-mode"; \
	colima stop --profile steps 2>/dev/null || true; \
	echo "  ✓ runner-mode torn down (config in ~/.config/runner-mode and the VM's disk stay)"
runner-mode-test: ## Hermetic suite for scripts/runner-mode.sh (pmset, ioreg, sudo, colima and friends stubbed)
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/runner-mode.sh $(DOTFILES_DIR)/scripts/runner-mode.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/runner-mode.test.sh

# Basalt Lab delivery (MacBook only): a LaunchAgent installs what the dev host pushes into ~/Inbox/mini/basalt-lab/
# (apps, tools, rating sets) and fetches the dataset once. docs/macbook.md §Basalt Lab delivery.
BASALT_LAB_LABEL := com.jkrumm.basalt-lab-install
.PHONY: basalt-lab-setup basalt-lab-teardown basalt-lab-install-test
basalt-lab-setup: ## MacBook only: link the installer and load its agent (skipped on the mini)
	@if [ "$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || true)" = "cache" ]; then \
		echo "    · basalt-lab-install is MacBook-only — skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/basalt-lab-install.sh"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs" "$(HOME)/Inbox/mini/basalt-lab" || exit 1; \
	$(MAKE) --no-print-directory _render-plists PLISTS="$(BASALT_LAB_LABEL)" || exit 1; \
	bash "$(DOTFILES_DIR)/scripts/agent-refresh.sh" "$(BASALT_LAB_LABEL)" \
		"$(DOTFILES_DIR)/scripts/basalt-lab-install.sh" || exit 1
basalt-lab-teardown: ## MacBook only: unload the installer agent and remove its plist (installed apps, ~/BasaltLab and the inbox stay)
	@PLIST="$(LAUNCHAGENTS)/$(BASALT_LAB_LABEL).plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST"; \
	echo "  ✓ basalt-lab-install torn down (installed apps, ~/BasaltLab and the inbox stay)"
basalt-lab-install-test: ## Hermetic suite for scripts/basalt-lab-install.sh (temp HOME, codesign stubbed)
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/basalt-lab-install.sh $(DOTFILES_DIR)/scripts/basalt-lab-install.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/basalt-lab-install.test.sh

# ~/SourceRoot/brain continuous sync through GitHub, every 5 minutes, on BOTH
# machines. The script picks its role off the secrets-backend marker: `cache`
# (mini) = source, pull + push only, never commits; `op` (MacBook) = mirror,
# pull + commit + push. GitHub is the hub and this agent is the only thing that
# pushes to it — obsidian-git is deliberately not installed, since a plugin
# committing on its own timer beside this one is two committers racing for
# .git/index.lock. Self-guards on a missing vault.
.PHONY: brain-sync-setup brain-sync-teardown
brain-sync-setup:
	@if [ ! -d "$(HOME)/SourceRoot/brain/.git" ]; then \
		echo "  brain-sync: no git vault at ~/SourceRoot/brain — skipping."; exit 0; fi; \
	mkdir -p "$(LAUNCHAGENTS)" || exit 1; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.brain-sync" PLIST_DIR="$(DOTFILES_DIR)/brain" || exit 1; \
	echo "    ↳ every 300s → pull --rebase, push (mirror role also commits); log: ~/Library/Logs/brain-sync.log"
brain-sync-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.brain-sync.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.brain-sync.json"; \
	echo "  ✓ brain-sync torn down (unloaded, plist and jobrun state removed)"

# The subtraction pass's enforcement half (docs/PRD.md phase 0.4): every launchd
# label loaded on this machine must appear in docs/architecture.md. Read-only,
# exits 1 on findings — a legit new agent gets a map row in the same change.
.PHONY: architecture-check
architecture-check:
	@bash $(DOTFILES_DIR)/scripts/architecture-check.sh

.PHONY: context-load context-load-check
context-load: ## What this repo's texts and every repo's AGENTS.md put into agent context, against the byte budgets (rules/writing-for-agents.md)
	@bun $(DOTFILES_DIR)/scripts/context-load.ts --repos $(ARGS)

context-load-check: ## Fail when an every-turn text of this repo is over budget (part of `make check`; the suite is in jobs-test)
	@bun $(DOTFILES_DIR)/scripts/context-load.ts --check

.PHONY: cli-refs cli-refs-check
cli-refs: ## Quoted CLI commands and flags of the agent texts that the live CLI does not have, the rules/clis.md rows, the skills' injected commands (ARGS="--root <dir> --json")
	@bun $(DOTFILES_DIR)/scripts/cli-refs.ts $(ARGS)

cli-refs-check: ## Fail on a stale quoted command or flag, a bad rules/clis.md row or a failing injected command; asks the installed CLIs' --help (a missing CLI is skipped); part of `make check`, the suite is cli-refs-test
	@bun $(DOTFILES_DIR)/scripts/cli-refs.ts

# The scripts/ suites in four workers. The files named here have a target of their own in CHECK_SERIAL, so they are left out.
JOBS_TEST_OWN := doctor-signals disk-budget ui-sdk-watch door-check storage-yaml presence-sync macwhisper-export cli-refs shared-chrome
JOBS_TEST_FILES := $(filter-out $(addprefix $(DOTFILES_DIR)/scripts/,$(addsuffix .test.ts,$(JOBS_TEST_OWN))),$(wildcard $(DOTFILES_DIR)/scripts/*.test.ts $(DOTFILES_DIR)/scripts/lib/*.test.ts))

.PHONY: jobs-test
jobs-test: ## bun test for jobrun + jobs-grade (deadline, lock, atomic write, every grade)
	@bun test --parallel=4 --timeout=30000 $(JOBS_TEST_FILES)

.PHONY: macwhisper-export-test cli-refs-test shared-chrome-test
macwhisper-export-test: ## bun test for scripts/macwhisper-export.ts
	@bun test $(DOTFILES_DIR)/scripts/macwhisper-export.test.ts
cli-refs-test: ## bun test for scripts/cli-refs.ts (fixture repos and fake CLIs)
	@bun test $(DOTFILES_DIR)/scripts/cli-refs.test.ts
shared-chrome-test: ## bun test for scripts/shared-chrome.ts
	@bun test $(DOTFILES_DIR)/scripts/shared-chrome.test.ts
CHECK_SERIAL += macwhisper-export-test cli-refs-test shared-chrome-test

.PHONY: cloudflare-test
cloudflare-test: ## bun test for skills/cloudflare/tunnel-ingress.py against a local fake API
	@bun test $(DOTFILES_DIR)/skills/cloudflare/
CHECK_SERIAL += cloudflare-test

.PHONY: architecture-check-test
architecture-check-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/architecture-check.sh $(DOTFILES_DIR)/scripts/architecture-check.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/architecture-check.test.sh

# Worktrees accumulate across the estate in four different parent directories
# (repo/.claude/worktrees/, ~/IuRoot/worktrees/, ~/IuRoot/.wt/, and inside the
# repo itself) and nothing ever reclaims them — see scripts/worktree-audit.sh's
# header. Read-only by default; -prune only removes clean, fully-merged ones.
.PHONY: worktree-audit worktree-prune
worktree-audit:
	@bash $(DOTFILES_DIR)/scripts/worktree-audit.sh
worktree-prune:
	@bash $(DOTFILES_DIR)/scripts/worktree-audit.sh --prune

.PHONY: worktree-audit-test
worktree-audit-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/worktree-audit.sh $(DOTFILES_DIR)/scripts/worktree-audit.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/worktree-audit.test.sh
CHECK_SERIAL += worktree-audit-test

# Persistent loopback forwards into the mini's dev databases, so dbOSK (and the
# mysql CLI, and any script) has a fixed endpoint that is simply always there.
# Declared state + the full "why not tailscale serve / not Caddy" argument:
# dbtunnel/tunnels.conf. MacBook-only in effect — the script no-ops on the mini,
# where these databases are already on loopback.
.PHONY: db-tunnel-setup db-tunnel-status db-tunnel-teardown
db-tunnel-setup:
	@mkdir -p "$(LAUNCHAGENTS)"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.db-tunnel" PLIST_DIR="$(DOTFILES_DIR)/dbtunnel"
	@awk 'NF && $$1 !~ /^#/ { printf "    ↳ 127.0.0.1:%s → %s:%s (%s)\n", $$1, $$2, $$4, substr($$0, index($$0,$$5)) }' "$(DOTFILES_DIR)/dbtunnel/tunnels.conf"
	@echo "    ↳ log: ~/Library/Logs/db-tunnel.log"
# Read-only, and deliberately probes the LOCAL end rather than asking launchd:
# `launchctl list` reports the job loaded whether or not the forward came up,
# which is the exact failure this target exists to catch.
db-tunnel-status:
	@launchctl list 2>/dev/null | grep -q com.jkrumm.db-tunnel \
		&& echo "  agent: loaded" || echo "  agent: NOT loaded — run 'make db-tunnel-setup'"
	@awk 'NF && $$1 !~ /^#/ { print $$1 }' "$(DOTFILES_DIR)/dbtunnel/tunnels.conf" | while read -r p; do \
		if nc -z -G 2 127.0.0.1 "$$p" 2>/dev/null; then echo "  ✓ 127.0.0.1:$$p open"; \
		else echo "  ✗ 127.0.0.1:$$p CLOSED"; fi; \
	done
db-tunnel-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.db-tunnel.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST"; \
	echo "  ✓ db-tunnel torn down (unloaded + plist removed)"

# ForkLift (MacBook): the file viewer instead of Finder, and forklift-zed on PATH for its
# "Open in Zed" tool. A no-op on the mini. `forklift-off` hands both back to Finder.
# Favorites and settings are UI-only (docs/macbook.md §ForkLift).
.PHONY: forklift-setup forklift-off
forklift-setup: ## MacBook: ForkLift answers Reveal in Finder and folder opens; forklift-zed on PATH
	@chmod +x "$(DOTFILES_DIR)/scripts/forklift-setup.sh" "$(DOTFILES_DIR)/scripts/forklift-zed"
	@$(MAKE) --no-print-directory _link SRC="$(DOTFILES_DIR)/scripts/forklift-zed" DST="$(HOME)/.local/bin/forklift-zed"
	@"$(DOTFILES_DIR)/scripts/forklift-setup.sh"
forklift-off: ## MacBook: Finder is the file viewer again (ForkLift stays installed)
	@"$(DOTFILES_DIR)/scripts/forklift-setup.sh" --off

# HomeLab Samba on both Macs: a 60 s + on-network-change LaunchAgent that
# remounts a stale share (macOS never reconnects SMB after sleep/roam), and a
# managed ~/Library/Preferences/nsmb.conf. Shares: dotfiles-private/smb-shares.conf.
# MacBook: Finder's Keychain entry + osascript, mounts in /Volumes. Mini (cache backend): the password
# from the secrets cache (op://homelab/samba/PASSWORD), mount_smbfs, mounts in ~/HomeLab. Converged by
# `make setup`; the teardown unloads the agent and removes the plist (shares are only mounts: unmount
# them with `diskutil unmount force ~/HomeLab/<share>`).
.PHONY: smb-keepalive-setup smb-keepalive-status smb-keepalive-teardown smb-keepalive-test
smb-keepalive-setup:
	@chmod +x "$(DOTFILES_DIR)/smb/smb-keepalive.sh"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _link SRC="$(DOTFILES_DIR)/smb/nsmb.conf" DST="$(HOME)/Library/Preferences/nsmb.conf" || exit 1; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.smb-keepalive" PLIST_DIR="$(DOTFILES_DIR)/smb" || exit 1; \
	echo "    ↳ shares: $(SECRETS_PRIVATE_REPO)/smb-shares.conf · log: ~/Library/Logs/smb-keepalive.log"
smb-keepalive-test:
	@shellcheck -S warning $(DOTFILES_DIR)/smb/smb-keepalive.sh $(DOTFILES_DIR)/smb/smb-mount.sh $(DOTFILES_DIR)/smb/smb-keepalive.test.sh
	@/bin/bash $(DOTFILES_DIR)/smb/smb-keepalive.test.sh
smb-keepalive-status:
	@launchctl print "gui/$$(id -u)/com.jkrumm.smb-keepalive" 2>/dev/null | grep -E '^\s+(state|last exit code|runs) =' \
		|| echo "  agent: NOT loaded — run 'make smb-keepalive-setup'"
	@tail -n 6 "$(HOME)/Library/Logs/smb-keepalive.log" 2>/dev/null || true
smb-keepalive-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.smb-keepalive.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	launchctl remove com.jkrumm.smb-keepalive.mount 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.smb-keepalive.json"; \
	[ -L "$(HOME)/Library/Preferences/nsmb.conf" ] && rm -f "$(HOME)/Library/Preferences/nsmb.conf"; \
	echo "  ✓ smb-keepalive torn down (unloaded, plist, jobrun state + nsmb.conf link removed)"

# The nightly (03:30) leftover-dirt sweep on the mini — commits any working tree
# the day's Claude Code sessions left dirty (the commit message is built
# from the diff) and pushes. It is NOT the sync layer: brain-sync above is, on a
# 5-minute interval on both machines. This is the backstop for the one thing
# brain-sync deliberately will not do, which is commit on the mini. Self-guards
# on a missing vault; the script's `git add -A` respects .gitignore, so secrets
# stay out.
.PHONY: brain-backup-setup brain-backup-teardown
brain-backup-setup:
	@if [ ! -d "$(HOME)/SourceRoot/brain/.git" ]; then \
		echo "  brain-backup: no git vault at ~/SourceRoot/brain — skipping."; exit 0; fi; \
	mkdir -p "$(LAUNCHAGENTS)" || exit 1; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.brain-backup" PLIST_DIR="$(DOTFILES_DIR)/brain" || exit 1; \
	echo "    ↳ nightly at 03:30 → commit + push to origin/master; log: ~/Library/Logs/brain-backup.log"
brain-backup-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.brain-backup.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.brain-backup.json"; \
	echo "  ✓ brain-backup torn down (unloaded, plist and jobrun state removed)"

# Content-refresh for the brain vault reader (~/SourceRoot/basalt-ui-obsidian,
# served as `brain-web` by Caddy's file_server on the mini). Downstream of
# brain-sync above: this polls the vault's git HEAD every 5 minutes and only
# rebuilds the reader's static site (`make refresh`) when it moved — there is
# nothing to restart, Caddy reads dist/ per request. Self-guards
# on a missing vault or a missing basalt-ui-obsidian checkout.
.PHONY: brain-web-refresh-setup brain-web-refresh-teardown
brain-web-refresh-setup:
	@if [ ! -d "$(HOME)/SourceRoot/brain/.git" ]; then \
		echo "  brain-web-refresh: no git vault at ~/SourceRoot/brain — skipping."; exit 0; fi; \
	if [ ! -d "$(HOME)/SourceRoot/basalt-ui-obsidian" ]; then \
		echo "  brain-web-refresh: no checkout at ~/SourceRoot/basalt-ui-obsidian — skipping."; exit 0; fi; \
	mkdir -p "$(LAUNCHAGENTS)" || exit 1; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.brain-web-refresh" PLIST_DIR="$(DOTFILES_DIR)/brain-web" || exit 1; \
	echo "    ↳ every 300s → rebuild apps/demo/dist when the vault's HEAD moves; log: ~/Library/Logs/brain-web-refresh.log"
brain-web-refresh-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.brain-web-refresh.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.brain-web-refresh.json"; \
	echo "  ✓ brain-web-refresh torn down (unloaded, plist and jobrun state removed)"

.PHONY: _setup-rules
_setup-rules:
	@echo "  Rules (global → ~/.claude/rules/)..."
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/rules" \
		DST="$(CLAUDE_DIR)/rules"

.PHONY: _setup-agents
_setup-agents:
	@echo "  Agents (global → ~/.claude/agents/)..."
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/agents" \
		DST="$(CLAUDE_DIR)/agents"

.PHONY: _setup-output-styles
_setup-output-styles:
	@echo "  Output styles (global → ~/.claude/output-styles/)..."
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/output-styles" \
		DST="$(CLAUDE_DIR)/output-styles"

.PHONY: _setup-hooks
_setup-hooks:
	@echo "  Hooks..."
	@mkdir -p $(CLAUDE_DIR)/hooks
	@# Hooks only — NOT *.test.ts. A bare *.ts glob also chmods the test file,
	@# which is imported by bun and never executed, so every `make setup` left
	@# a stray 100644 -> 100755 mode change in `git status`.
	@find $(DOTFILES_DIR)/hooks -maxdepth 1 -name '*.ts' ! -name '*.test.ts' -exec chmod +x {} +
	@# notify.ts (osascript desktop notifications) was replaced by session-env.ts.
	@[ -L $(CLAUDE_DIR)/hooks/notify.ts ] && rm -f $(CLAUDE_DIR)/hooks/notify.ts || true
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/session-env.ts" \
		DST="$(CLAUDE_DIR)/hooks/session-env.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/hc-session-label.ts" \
		DST="$(CLAUDE_DIR)/hooks/hc-session-label.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/hermes-notify.ts" \
		DST="$(CLAUDE_DIR)/hooks/hermes-notify.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/bash-guard.ts" \
		DST="$(CLAUDE_DIR)/hooks/bash-guard.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/protect-branches.ts" \
		DST="$(CLAUDE_DIR)/hooks/protect-branches.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/docker-makefile.ts" \
		DST="$(CLAUDE_DIR)/hooks/docker-makefile.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/broad-kill-guard.ts" \
		DST="$(CLAUDE_DIR)/hooks/broad-kill-guard.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/review-bypass-guard.ts" \
		DST="$(CLAUDE_DIR)/hooks/review-bypass-guard.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/herdr-core-guard.ts" \
		DST="$(CLAUDE_DIR)/hooks/herdr-core-guard.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/launchd-env-guard.ts" \
		DST="$(CLAUDE_DIR)/hooks/launchd-env-guard.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/test-slot.ts" \
		DST="$(CLAUDE_DIR)/hooks/test-slot.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/permission-allow.ts" \
		DST="$(CLAUDE_DIR)/hooks/permission-allow.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/machine-role.ts" \
		DST="$(CLAUDE_DIR)/hooks/machine-role.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/model-discipline.ts" \
		DST="$(CLAUDE_DIR)/hooks/model-discipline.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/iu-model-guard.ts" \
		DST="$(CLAUDE_DIR)/hooks/iu-model-guard.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/web-fetch-route.ts" \
		DST="$(CLAUDE_DIR)/hooks/web-fetch-route.ts"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/hooks/nested-agents.ts" \
		DST="$(CLAUDE_DIR)/hooks/nested-agents.ts"
	@# Shared PR-required denylist — read by protect-branches.ts, also drives github-config.sh
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/pr-required-repos.json" \
		DST="$(CLAUDE_DIR)/pr-required-repos.json"

.PHONY: _setup-scripts
_setup-scripts:
	@echo "  Scripts..."
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/statusline.sh" \
		DST="$(CLAUDE_DIR)/statusline.sh"
	@[ -L $(CLAUDE_DIR)/fetch_usage.py ] && rm -f $(CLAUDE_DIR)/fetch_usage.py || true
	@# keyprobe is the ONLY unambiguous test for the Hyper key, and both brain
	@# cards tell you to run it — so it has to exist on every machine, not just
	@# the one where it was first written. ~/.local/bin so it is on PATH for
	@# non-interactive shells too (see _setup-zshenv).
	@mkdir -p "$(HOME)/.local/bin"
	@chmod +x $(DOTFILES_DIR)/scripts/keyprobe.py
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/keyprobe.py" \
		DST="$(HOME)/.local/bin/keyprobe"
	@# rd, ask-human: agent-control commands as real executables on PATH
	@# (not only zsh functions), so ssh remote commands, OpenCode and
	@# agw workers resolve them.
	@chmod +x $(DOTFILES_DIR)/scripts/remote-dev.sh $(DOTFILES_DIR)/scripts/ask-human.sh $(DOTFILES_DIR)/scripts/ask-human-local.sh $(DOTFILES_DIR)/scripts/agent-note.sh
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/remote-dev.sh" \
		DST="$(HOME)/.local/bin/rd"
	@# ask-human is the entry point: ask-human.sh on the mini; on the MacBook the same with the dialog local (ask-human-local.sh)
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/ask-human-local.sh" \
		DST="$(HOME)/.local/bin/ask-human"
	@# macbook-file: list, fetch and drop files on the MacBook from the mini (docs/remote-dev.md §Files)
	@chmod +x $(DOTFILES_DIR)/scripts/macbook-file.sh
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/macbook-file.sh" \
		DST="$(HOME)/.local/bin/macbook-file"
	@# agent-note: agent to agent across the machines (docs/remote-dev.md §Agent notes)
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/agent-note.sh" \
		DST="$(HOME)/.local/bin/agent-note"
	@# rollhook: the RollHook CLI (pinned release binary under ~/.local/libexec/rollhook, launcher on PATH; skills/rollhook)
	@chmod +x $(DOTFILES_DIR)/scripts/rollhook.sh $(DOTFILES_DIR)/scripts/rollhook-install.sh
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/rollhook.sh" \
		DST="$(HOME)/.local/bin/rollhook"
	@bash $(DOTFILES_DIR)/scripts/rollhook-install.sh || echo "    ✗ rollhook install failed — make rollhook-install"
	@# oc-lead: a factory lead on OpenCode as one executable (docs/opencode.md §A factory lead)
	@chmod +x $(DOTFILES_DIR)/scripts/oc-lead
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/oc-lead" \
		DST="$(HOME)/.local/bin/oc-lead"
	@$(MAKE) --no-print-directory paper-link || echo "    ✗ paper-link failed — run: make paper-link"
	@# hl: HomeLab files over S3 (rclone + an env-defined remote; key per machine)
	@chmod +x $(DOTFILES_DIR)/scripts/hl
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/hl" \
		DST="$(HOME)/.local/bin/hl"
	@# cargo-target-seed: the one warm-cargo-target tool for every Rust repo (docs/cargo-target-seed.md)
	@chmod +x $(DOTFILES_DIR)/scripts/cargo-target-seed.sh
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/cargo-target-seed.sh" \
		DST="$(HOME)/.local/bin/cargo-target-seed"
	@# jobrun + jobs-grade: bun/TS (shebang `env bun`; launchd plists must put bun on PATH)
	@chmod +x $(DOTFILES_DIR)/scripts/jobrun.ts $(DOTFILES_DIR)/scripts/lib/jobs-grade.ts
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/jobrun.ts" \
		DST="$(HOME)/.local/bin/jobrun"
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/lib/jobs-grade.ts" \
		DST="$(HOME)/.local/bin/jobs-grade"
	@# shared-chrome: the one headless Chrome the browse path drives (ensure/status/stop)
	@chmod +x $(DOTFILES_DIR)/scripts/shared-chrome.ts
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/shared-chrome.ts" \
		DST="$(HOME)/.local/bin/shared-chrome"
	@# agent-dispatch was deleted; its link is left dangling on machines that
	@# installed it. -L is true for a dangling link too; a real file is never touched.
	@if [ -L "$(HOME)/.local/bin/agent-dispatch" ]; then \
		rm -f "$(HOME)/.local/bin/agent-dispatch"; \
		echo "    ✓ removed stale agent-dispatch link"; \
	fi
	@# warden was switched off 2026-10-27; its exec wrapper is removed where this repo
	@# once wrote it (a wrapper into SourceRoot/warden only — anything else is left alone).
	@if [ -f "$(HOME)/.local/bin/warden" ] && grep -q 'SourceRoot/warden/scripts/warden' "$(HOME)/.local/bin/warden" 2>/dev/null; then \
		rm -f "$(HOME)/.local/bin/warden"; \
		echo "    ✓ removed retired warden wrapper"; \
	fi
	@# Links this repo once wrote and no longer does (config/retired-links, one path per
	@# line). Only symlinks are removed: a real file at the path, and everything else
	@# in the same directory, stays.
	@while IFS= read -r p; do \
		case "$$p" in ''|'#'*) continue ;; esac; \
		p="$(HOME)/$$p"; \
		if [ -L "$$p" ]; then rm -f "$$p"; echo "    ✓ removed retired link $$p"; fi; \
	done < "$(DOTFILES_DIR)/config/retired-links"
	@# ask-human.sh's push half: one ntfy message (topic factory) per enqueued request.
	@# Cache backend only — the queue is written on the mini; on the MacBook the
	@# human is the one enqueuing and needs no nudge.
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" = "cache" ]; then \
		mkdir -p "$(HOME)/.config/human-queue"; \
		chmod +x $(DOTFILES_DIR)/scripts/human-queue-notify-hook.sh; \
		$(MAKE) --no-print-directory _link \
			SRC="$(DOTFILES_DIR)/scripts/human-queue-notify-hook.sh" \
			DST="$(HOME)/.config/human-queue/notify-hook"; \
	else \
		echo "    · human-queue notify hook (cache backend only — skipped)"; \
	fi

.PHONY: _setup-zshenv
# ~/.zshenv is the ONLY startup file zsh reads for a non-interactive,
# non-login shell — which is exactly what `ssh host -- <cmd>` gets. macOS runs
# path_helper from /etc/zprofile, but that is a LOGIN file, so a bare
# `ssh mini 'hc …'` lands with PATH=/usr/bin:/bin:/usr/sbin:/sbin and no
# Homebrew at all — silently forcing every remote automation to hand-prefix
# the PATH.
#
# The file is NOT symlinked: third-party installers (cargo, …) append
# to it and would clobber a symlink into the repo. Append an idempotent guarded
# block instead, and prepend rather than append to PATH so brew wins over any
# system binary of the same name — matching what config/zsh/path.zsh already
# does for interactive shells.
_setup-zshenv:
	@echo "  zshenv (non-interactive PATH — ssh remote commands)..."
	@ZSHENV="$(HOME)/.zshenv"; \
	MARKER="# >>> dotfiles: non-interactive PATH >>>"; \
	LEGACY="# >>> dotfiles: homebrew PATH >>>"; \
	if [ -f "$$ZSHENV" ] && grep -qF "$$LEGACY" "$$ZSHENV"; then \
		sed -i '' '/# >>> dotfiles: homebrew PATH >>>/,/# <<< dotfiles: homebrew PATH <<</d' "$$ZSHENV"; \
		echo "    ✓ removed superseded PATH block (homebrew-only)"; \
	fi; \
	if [ -f "$$ZSHENV" ] && grep -qF "$$MARKER" "$$ZSHENV"; then \
		echo "    · ~/.zshenv PATH block (ok)"; \
	else \
		BREW_PREFIX="$$(/usr/bin/env brew --prefix 2>/dev/null || echo /opt/homebrew)"; \
		{ \
			echo ""; \
			echo "$$MARKER"; \
			echo "# Managed by dotfiles (make setup). zsh reads ONLY this file for"; \
			echo "# non-interactive non-login shells — \`ssh host -- cmd\`. Without it"; \
			echo "# that path can't see Homebrew."; \
			echo "case \":\$$PATH:\" in"; \
			echo "  *\":$$BREW_PREFIX/bin:\"*) ;;"; \
			echo "  *) export PATH=\"$$BREW_PREFIX/bin:$$BREW_PREFIX/sbin:\$$PATH\" ;;"; \
			echo "esac"; \
			echo "# ~/.local/bin holds claude, secrets-run and imgcli — none of them"; \
			echo "# Homebrew-managed, all of them needed by remote automation."; \
			echo "case \":\$$PATH:\" in"; \
			echo "  *\":\$$HOME/.local/bin:\"*) ;;"; \
			echo "  *) export PATH=\"\$$HOME/.local/bin:\$$PATH\" ;;"; \
			echo "esac"; \
			echo "# <<< dotfiles: non-interactive PATH <<<"; \
		} >> "$$ZSHENV"; \
		echo "    ✓ ~/.zshenv PATH block appended"; \
	fi
	@ZSHENV="$(HOME)/.zshenv"; \
	MARKER="# >>> dotfiles: claude max auth >>>"; \
	if [ -f "$$ZSHENV" ] && grep -qF "$$MARKER" "$$ZSHENV"; then \
		echo "    · ~/.zshenv claude-auth block (ok)"; \
	else \
		{ \
			echo ""; \
			echo "$$MARKER"; \
			echo "# Managed by dotfiles (make setup). MUST come after the PATH block"; \
			echo "# above — the wrapper calls secrets-run, which lives in ~/.local/bin."; \
			echo "# ~/.zshrc already sources conf.d for interactive shells; this line is"; \
			echo "# what carries the wrapper into \`ssh mini 'claude --bg …'\`, which reads"; \
			echo "# ONLY this file. Sourcing it twice is a no-op (it just defines a"; \
			echo "# function). Self-gates on the 'cache' secrets backend, so a thin"; \
			echo "# client picks up nothing."; \
			echo "[ -r \"\$$HOME/.zsh/conf.d/claude-auth.zsh\" ] && . \"\$$HOME/.zsh/conf.d/claude-auth.zsh\""; \
			echo "# <<< dotfiles: claude max auth <<<"; \
		} >> "$$ZSHENV"; \
		echo "    ✓ ~/.zshenv claude-auth block appended"; \
	fi
	@ZSHENV="$(HOME)/.zshenv"; \
	MARKER="# >>> dotfiles: 1password ssh agent >>>"; \
	if [ -f "$$ZSHENV" ] && grep -qF "$$MARKER" "$$ZSHENV"; then \
		echo "    · ~/.zshenv ssh-agent block (ok)"; \
	else \
		{ \
			echo ""; \
			echo "$$MARKER"; \
			echo "# Managed by dotfiles (make setup). Carries the 1Password SSH agent"; \
			echo "# into non-interactive shells, which read ONLY this file — without it"; \
			echo "# git on the MacBook has no identity at all. Self-gates on the 'op'"; \
			echo "# secrets backend, so the headless mini picks up nothing (exporting"; \
			echo "# that socket there hangs on a biometric prompt)."; \
			echo "[ -r \"\$$HOME/.zsh/conf.d/ssh-agent.zsh\" ] && . \"\$$HOME/.zsh/conf.d/ssh-agent.zsh\""; \
			echo "# <<< dotfiles: 1password ssh agent <<<"; \
		} >> "$$ZSHENV"; \
		echo "    ✓ ~/.zshenv ssh-agent block appended"; \
	fi

.PHONY: _setup-skills
_setup-skills:
	@echo "  Skills (global → ~/.claude/skills/)..."
	@mkdir -p $(CLAUDE_DIR)/skills
	@for skill in $(DOTFILES_DIR)/skills/*/; do \
		name=$$(basename "$$skill"); \
		$(MAKE) --no-print-directory _link SRC="$$skill" DST="$(CLAUDE_DIR)/skills/$$name"; \
	done
	@# A skill deleted here leaves a dangling symlink live, and Claude Code lists
	@# it as a skill that then fails to load. Prune links whose target is gone —
	@# only symlinks into this repo, never a directory someone placed there by hand.
	@for link in $(CLAUDE_DIR)/skills/*; do \
		[ -L "$$link" ] || continue; \
		case "$$(readlink "$$link")" in $(DOTFILES_DIR)/skills/*) ;; *) continue ;; esac; \
		[ -e "$$link" ] || { rm -f "$$link"; echo "    ✓ pruned dead skill link $$(basename "$$link")"; }; \
	done

.PHONY: _setup-imgcli
_setup-imgcli:
	@echo "  imgcli (→ ~/.local/bin, same PATH lane as secrets-run)..."
	@mkdir -p "$(HOME)/.local/bin"
	@chmod +x $(DOTFILES_DIR)/skills/img/scripts/imgcli
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/skills/img/scripts/imgcli" \
		DST="$(HOME)/.local/bin/imgcli"

.PHONY: _setup-settings
_setup-settings:
	@echo "  Claude Code settings..."
	@$(MAKE) --no-print-directory _render-settings SETTINGS_DIR="$(CLAUDE_DIR)"

# Template -> <SETTINGS_DIR>/settings.json. Shared by ~/.claude and every extra
# account dir (claude-accounts-setup); settings.json is rendered, never symlinked.
.PHONY: _render-settings
_render-settings:
	@tmp=$$(mktemp "$(SETTINGS_DIR)/.settings.XXXXXX") || exit 1; \
	if [ ! -f "$(SETTINGS_DIR)/settings.json" ]; then \
		jq 'del(._NOTE)' "$(DOTFILES_DIR)/config/settings.template.json" > "$$tmp" \
		&& mv "$$tmp" "$(SETTINGS_DIR)/settings.json" \
		|| { rm -f "$$tmp"; exit 1; }; \
		echo "    ✓ $(SETTINGS_DIR)/settings.json created from template"; \
	else \
		jq --slurpfile existing "$(SETTINGS_DIR)/settings.json" \
			'del(._NOTE) * ($$existing[0] | {model, effortLevel, alwaysThinkingEnabled} | with_entries(select(.value != null)))' \
			"$(DOTFILES_DIR)/config/settings.template.json" > "$$tmp" \
		&& mv "$$tmp" "$(SETTINGS_DIR)/settings.json" \
		|| { rm -f "$$tmp"; exit 1; }; \
		echo "    ✓ $(SETTINGS_DIR)/settings.json merged (template applied, model/effort preserved, permissions from the template)"; \
	fi
	@# The factory hooks come from the factory checkout, not the template. Every entry carrying a `factory hook` command
	@# is subtracted from every event first — an event hooks.json no longer keeps leaves nothing behind — then the current
	@# entries are appended once each, so a re-render or a stale inline copy never duplicates. Missing = warn, go on.
	@hooks="$(FACTORY_DIR)/integrations/claude-code/hooks.json"; \
	if [ ! -f "$$hooks" ]; then \
		echo "    ! factory hooks not installed: $$hooks missing"; \
	else \
		tmp=$$(mktemp "$(SETTINGS_DIR)/.settings.XXXXXX") || exit 1; \
		jq --slurpfile f "$$hooks" '.hooks = (((.hooks // {}) | with_entries(.value |= map(select(any(.hooks[]?; (.command // "") | contains("factory hook")) | not))) | with_entries(select(.value | length > 0))) | reduce ($$f[0].hooks | keys[]) as $$e (.; .[$$e] = (((.[$$e] // []) - $$f[0].hooks[$$e]) + $$f[0].hooks[$$e])))' \
			"$(SETTINGS_DIR)/settings.json" > "$$tmp" \
		&& mv "$$tmp" "$(SETTINGS_DIR)/settings.json" \
		|| { rm -f "$$tmp"; exit 1; }; \
		echo "    ✓ factory hooks synced from $$hooks"; \
	fi

# One dir per registry account that has one (config/claude-accounts.json): shared
# pieces symlinked to ~/.claude, settings.json rendered. Credentials and
# .claude.json are never touched. Idempotent.
# Enabled registry accounts, one word each: "-" = the default ~/.claude (CLAUDE_CONFIG_DIR unset), else the
# dir. User-scope MCP servers live in each account's own .claude.json, so a registration runs once per
# account: wrap it as `$(CLAUDE_EACH_ACCOUNT) <cmds>; $(CLAUDE_EACH_END)`.
CLAUDE_ACCOUNT_DIRS = $(shell jq -r '.accounts[] | select(.enabled) | (.dir // "-")' "$(DOTFILES_DIR)/config/claude-accounts.json" 2>/dev/null || echo -)
CLAUDE_EACH_ACCOUNT = for d in $(CLAUDE_ACCOUNT_DIRS); do ( if [ "$$d" = "-" ]; then unset CLAUDE_CONFIG_DIR; else CLAUDE_CONFIG_DIR=$$(printf %s "$$d" | sed "s|^~|$$HOME|"); export CLAUDE_CONFIG_DIR; fi;
CLAUDE_EACH_END = ) || exit 1; done
# registration only (doctor stays read-only): a never-used account dir must exist before `claude mcp add` writes into it
CLAUDE_MKDIR = [ -z "$$CLAUDE_CONFIG_DIR" ] || mkdir -p "$$CLAUDE_CONFIG_DIR";
# project-local chrome-devtools entries in the current account's .claude.json (see scripts/claude-project-mcp.sh);
# run inside CLAUDE_EACH_ACCOUNT. The check prints ✗ lines and never aborts the doctor.
CLAUDE_JSON_OF_ACCOUNT = "$${CLAUDE_CONFIG_DIR:-$$HOME}/.claude.json" "$${CLAUDE_CONFIG_DIR:-default account}"
CLAUDE_CHECK_PROJECT_MCP = bash "$(DOTFILES_DIR)/scripts/claude-project-mcp.sh" check $(CLAUDE_JSON_OF_ACCOUNT) || true;
CLAUDE_CLEAN_PROJECT_MCP = bash "$(DOTFILES_DIR)/scripts/claude-project-mcp.sh" clean $(CLAUDE_JSON_OF_ACCOUNT) || true;
# doctor: is MCP server $(1) registered in every enabled account?
CLAUDE_MCP_CHECK = $(CLAUDE_EACH_ACCOUNT) a="$${CLAUDE_CONFIG_DIR:-default account}"; if claude mcp list 2>/dev/null | grep -q "$(1)"; then echo "    ✓ $(1) MCP registered ($$a)"; else echo "    ✗ $(1) MCP [not registered for $$a — run make setup]"; fi; $(CLAUDE_EACH_END)

.PHONY: claude-accounts-setup
claude-accounts-setup: ## Create/refresh extra Claude account dirs (symlinks to ~/.claude + rendered settings.json)
	@echo "  Claude accounts..."
	@chmod +x $(DOTFILES_DIR)/scripts/claude-account-sync.sh
	@mkdir -p "$(HOME)/.local/bin"
	@$(MAKE) --no-print-directory claude-account-link
	@# The rendered settings name this hook with onFailure=block: link it before any render can.
	@mkdir -p "$(CLAUDE_DIR)/hooks"
	@$(MAKE) --no-print-directory _link SRC="$(DOTFILES_DIR)/hooks/bash-guard.ts" DST="$(CLAUDE_DIR)/hooks/bash-guard.ts"
	@chmod +x $(DOTFILES_DIR)/scripts/claude-relogin.sh $(DOTFILES_DIR)/scripts/claude-login-browser.sh
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/scripts/claude-relogin.sh" \
		DST="$(HOME)/.local/bin/claude-relogin"
	@dirs=$$(jq -r '.accounts[] | select(.dir != null) | .dir' "$(DOTFILES_DIR)/config/claude-accounts.json") || exit 1; \
	[ -n "$$dirs" ] || { echo "    ✗ no account dirs in config/claude-accounts.json"; exit 1; }; \
	for dir in $$dirs; do \
		dir=$$(echo "$$dir" | sed "s|^~|$(HOME)|"); \
		mkdir -p "$$dir" || exit 1; \
		for item in skills agents hooks rules output-styles commands plugins CLAUDE.md projects logs; do \
			if [ -e "$(CLAUDE_DIR)/$$item" ]; then \
				$(MAKE) --no-print-directory _link SRC="$(CLAUDE_DIR)/$$item" DST="$$dir/$$item" || exit 1; \
			fi; \
		done; \
		$(MAKE) --no-print-directory _render-settings SETTINGS_DIR="$$dir" || exit 1; \
	done
	@# A fresh account dir asks "trust this folder?" on first start in $$HOME and that blocks a headless `claude` start.
	@bash $(DOTFILES_DIR)/scripts/claude-pretrust.sh "$(HOME)" || echo "    ✗ could not pre-trust $(HOME) in every account's .claude.json"
	@# ...and so does every other folder the default account already trusts (never loosens; skips accounts not logged in yet).
	@bash $(DOTFILES_DIR)/scripts/claude-trust-sync.sh || echo "    ✗ could not sync folder trust into every account's .claude.json"

# `claude-account` is the factory's accounts package (docs/claude-accounts.md §Package). Mini: the CLI entry in the live
# release, so a deploy moves it. MacBook (no factory checkout): a copy of the built file that scripts/claude-account-sync.sh
# keeps level. The registry is linked to the path the package reads.
CA_BIN = $(HOME)/.local/bin/claude-account
CA_CFG = $(HOME)/.config/claude-accounts
CA_PKG_MINI = $(HOME)/.software-factory/current/packages/accounts/bin/claude-account.ts
CA_PKG_COPY = $(HOME)/.local/share/claude-account/claude-account

.PHONY: claude-account-link
claude-account-link: ## Point claude-account at the factory accounts package and link the registry (what setup and the MacBook's dotfiles-sync run)
	@mkdir -p "$(HOME)/.local/bin" "$(CA_CFG)"
	@src="$(CA_PKG_MINI)"; \
	if [ ! -x "$$src" ]; then \
		bash "$(DOTFILES_DIR)/scripts/claude-account-sync.sh" || { echo "    ✗ no accounts package: no factory release here and the sync from the mini failed"; exit 1; }; \
		src="$(CA_PKG_COPY)"; \
	fi; \
	[ -x "$$src" ] || { echo "    ✗ $$src is not executable"; exit 1; }; \
	$(MAKE) --no-print-directory _link SRC="$(DOTFILES_DIR)/config/claude-accounts.json" DST="$(CA_CFG)/registry.json" && \
	$(MAKE) --no-print-directory _link SRC="$$src" DST="$(CA_BIN)" && \
	echo "    ↳ $$("$(CA_BIN)" --version) → $$(readlink "$(CA_BIN)")"

# Read-only proof that every launcher/spawner lands on the intended account (also run by `make doctor`).
.PHONY: claude-accounts-verify claude-accounts-stamp claude-accounts-e2e claude-accounts-poll-setup claude-accounts-poll-teardown
claude-accounts-verify: ## Prove launchers, pickers, keychain, quota and attribution contracts for every Claude account (read-only)
	@bash $(DOTFILES_DIR)/scripts/claude-accounts-verify.sh
claude-accounts-stamp: ## Run verify; on no FAIL record the running Claude Code version as verified (clears the heartbeat's unverified-version WARN)
	@bash $(DOTFILES_DIR)/scripts/claude-accounts-verify.sh || { echo "  ✗ verify has FAIL rows — version not stamped"; exit 1; }
	@d="$${CLAUDE_ACCOUNTS_STATE_DIR:-$(HOME)/.local/state/claude-accounts}"; mkdir -p "$$d" && \
	v=$$($(HOME)/.local/bin/claude --version | awk '{print $$1}') && [ -n "$$v" ] && printf '%s\n' "$$v" > "$$d/verified-version" && echo "  ✓ stamped Claude Code $$v"
claude-accounts-e2e: ## Real claude -p per account + usage-tracker ingest + break tests (spends a few Haiku tokens; ARGS=--subagent adds a subagent run)
	@bash $(DOTFILES_DIR)/scripts/claude-accounts-e2e.sh $(ARGS)

# Quota poller + login keepalive (`claude-account poll --daemon`, a KeepAlive agent). Both machines: an idle account's
# sample must never age past the picker's 6 h window, wherever the pick runs (the mini and the MacBook each keep their
# own cache). Setup retires the hourly jobrun job it replaces, so no machine runs both; its jobrun state file goes too,
# or jobs-grade would grade the retired label `unloaded` forever. agent-refresh restarts a poller older than the
# claude-account it runs.
claude-accounts-poll-setup:
	@[ -x "$(CA_BIN)" ] || { echo "    ✗ ~/.local/bin/claude-account missing — run make setup (claude-accounts-poll needs it)"; exit 1; }; \
	OLD="$(LAUNCHAGENTS)/com.jkrumm.claude-accounts-keepalive.plist"; \
	if [ -f "$$OLD" ]; then launchctl unload "$$OLD" 2>/dev/null || true; echo "    ✓ com.jkrumm.claude-accounts-keepalive retired"; fi; \
	rm -f "$$OLD" "$(JOBRUN_STATE_DIR)/com.jkrumm.claude-accounts-keepalive.json"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.claude-accounts-poll" PLIST_DIR="$(DOTFILES_DIR)/launchd" || exit 1; \
	bash "$(DOTFILES_DIR)/scripts/agent-refresh.sh" com.jkrumm.claude-accounts-poll "$$(realpath "$(CA_BIN)")" || exit 1; \
	echo "    ↳ claude-account poll --daemon (0 tokens); log: ~/Library/Logs/claude-accounts-poll.log"
claude-accounts-poll-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.claude-accounts-poll.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST"; \
	echo "  ✓ claude-accounts-poll torn down (unloaded, plist removed)"

# basalt-server's reference app: the plist is installed and never loaded here. The basalt-server deploy creates
# ~/.basalt-reference/current and loads the label on its first run; until then a load
# would crash-loop on the missing launch script. A later plist change needs bootout and bootstrap by hand (its restart is kickstart -k, which keeps the old environment). Mini only (the backend check mini-apps-setup uses), so the MacBook's setup skips it.
# It also writes the file launch.sh reads the API token through (a reference, never the value): basalt-server's public
# repo may not name one, so this is its only home besides the host.
BASALT_REFERENCE_LABEL := com.jkrumm.basalt-reference
BASALT_REFERENCE_ENV_LINE := API_TOKEN=op://mini/basalt-reference/API_TOKEN
.PHONY: basalt-reference-setup
basalt-reference-setup: ## Install the basalt-reference env.tpl and LaunchAgent plist without loading it (mini only)
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — basalt-reference skipped"; exit 0; fi; \
	ENV_TPL="$(HOME)/.basalt-reference/env.tpl"; \
	mkdir -p "$(HOME)/.basalt-reference" || exit 1; \
	if [ "$$(cat "$$ENV_TPL" 2>/dev/null)" != "$(BASALT_REFERENCE_ENV_LINE)" ]; then \
		( umask 077; printf '%s\n' "$(BASALT_REFERENCE_ENV_LINE)" > "$$ENV_TPL" ) || exit 1; \
		echo "    ✓ $$ENV_TPL written"; \
	fi; \
	chmod 600 "$$ENV_TPL" || exit 1; \
	SRC="$(DOTFILES_DIR)/launchd/$(BASALT_REFERENCE_LABEL).plist.template"; \
	DST="$(LAUNCHAGENTS)/$(BASALT_REFERENCE_LABEL).plist"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	TMP="$$(mktemp)"; \
	sed -e "s|__HOME__|$(HOME)|g" "$$SRC" > "$$TMP" || { rm -f "$$TMP"; exit 1; }; \
	plutil -lint "$$TMP" >/dev/null || { rm -f "$$TMP"; echo "    ✗ the rendered plist is invalid"; exit 1; }; \
	if [ -f "$$DST" ] && diff -q "$$TMP" "$$DST" >/dev/null 2>&1; then \
		rm -f "$$TMP"; echo "    · $(BASALT_REFERENCE_LABEL) (up to date, not loaded by setup)"; \
	else \
		mv "$$TMP" "$$DST"; \
		if launchctl print "gui/$$(id -u)/$(BASALT_REFERENCE_LABEL)" >/dev/null 2>&1; then \
			echo "    ! $(BASALT_REFERENCE_LABEL) installed; the loaded job keeps the old plist: launchctl bootout, then bootstrap"; \
		else \
			echo "    ✓ $(BASALT_REFERENCE_LABEL) (installed, not loaded: the basalt-server deploy loads it)"; \
		fi; \
	fi

# The mail core (row mail-host; the app is argo's apps/mail-core, row mail-core): the plist is installed and never
# loaded here. The argo deploy creates ~/.mail-core/current and loads the label on its first run, and re-reads the plist
# each time it restarts the core; a changed plist alone reloads nothing. Before the first deploy a load would crash-loop on
# the missing launch script. Mini only (the backend check mini-apps-setup uses), so the MacBook's setup skips it. It also writes the env.tpl launch.sh reads through secrets-run: op://
# references, the Bridge address (the homelab's tailnet name, tcp:1143 granted to tag:devhost; Bridge runs in combined mode: one
# login, IMAP_USER and IMAP_PASSWORD, for IMAP and SMTP (SMTP_HOST, SMTP_PORT; MAIL_FROM_NAME is the name recipients see), and IMAP_ADDRESSES names the addresses the core makes an account of) and the documents root (the
# Dokumente share's mount on this host; the attachment export writes Eingang/Mail below it through `hc exec`), never a value. The
# Google OAuth client (op://mini/google-mail-oauth, served by the mini's service account) is in the file as well, with the key the
# core encrypts the Google refresh token with (op://mini/mail-core/GOOGLE_TOKEN_KEY: 32 random bytes in base64) and the one
# Gmail account it reads through the API (GOOGLE_ACCOUNT): no Gmail password is held. Every mail secret and its reader:
# docs/mail-secrets.md.
# MAIL_CORE_TOKEN_FINANCES is the finances app's own read key (the ING read-due report).
# MAIL_CORE_TOKEN_SESSION is the owner-session bearer (the name must stay `session`: launch.sh derives it from the variable): the VPS
# app's cleanup page forwards as that caller, the only one that may execute or dismiss a batch. The VPS reaches the core through
# the `tailscale serve` row on :8797 (dotfiles-private/tailscale-serve.mini.conf, ACL grant tag:vps -> tag:devhost tcp:8797).
# MAIL_CORE_TOKEN_WRITER is the host's write key (drafts, labels, flags, calendar events) and MAIL_CORE_TOKEN_VERIFY the key of
# the live write check (argo's `make verify-mail-core-writes`): MAIL_CORE_WRITE_KEYS=writer,verify names both (the lowercase name of a
# MAIL_CORE_TOKEN_ entry; an unknown name stops the boot). Besides `session`, every other key gets 403 on the write routes. The
# CLI file below carries the read-only `agent` key: an agent session asks for the writer key by name to draft, label, flag or change
# calendar events, and never sends.
# The classifier runs on Haiku through the agw inference gateway on loopback, paid by the Claude API credit (owner, 2026-12-07;
# effort low from email-gateway's replay of stored verdicts). LLM_API_KEY is the gateway's door token for caller `mail-core`:
# setup writes the same value into the gateway's door-token file (scripts/door-token.sh).
# Telemetry goes to the host agent's loopback receiver (docs/host-agent.md): no key, and it queues on disk while ClickStack is away.
MAIL_CORE_LABEL := com.jkrumm.mail-core
define MAIL_CORE_ENV
IMAP_HOST=homelab
IMAP_PORT=1143
SMTP_HOST=homelab
SMTP_PORT=1025
MAIL_FROM_NAME=op://mini/mail-core/MAIL_FROM_NAME
IMAP_USER=op://mini/mail-core/BRIDGE_USER
IMAP_PASSWORD=op://mini/mail-core/BRIDGE_PASSWORD
IMAP_ADDRESSES=op://mini/mail-core/BRIDGE_ADDRESSES
GOOGLE_ACCOUNT=op://mini/mail-core/GOOGLE_ACCOUNT
GOOGLE_CLIENT_ID=op://mini/google-mail-oauth/CLIENT_ID
GOOGLE_CLIENT_SECRET=op://mini/google-mail-oauth/CLIENT_SECRET
GOOGLE_REDIRECT_URL=op://mini/google-mail-oauth/REDIRECT_URL
GOOGLE_TOKEN_KEY=op://mini/mail-core/GOOGLE_TOKEN_KEY
IMAP_TLS_INSECURE=true
MAIL_CORE_TOKEN_AGENT=op://mini/mail-core/AGENT_TOKEN
MAIL_CORE_TOKEN_ARGO=op://mini/mail-core/ARGO_TOKEN
MAIL_CORE_TOKEN_FINANCES=op://mini/mail-core/FINANCES_TOKEN
MAIL_CORE_TOKEN_SESSION=op://mini/mail-core/SESSION_TOKEN
MAIL_CORE_TOKEN_WRITER=op://mini/mail-core/WRITER_TOKEN
MAIL_CORE_TOKEN_VERIFY=op://mini/mail-core/TOKEN_VERIFY
MAIL_CORE_WRITE_KEYS=writer,verify
MAIL_CORE_PASSKEY_ORIGIN=op://mini/mail-core/PASSKEY_ORIGIN
DOCUMENTS_DIR=$(HOME)/HomeLab/SSD/Dokumente
LLM_WIRE=anthropic
LLM_BASE_URL=http://127.0.0.1:7794/anthropic
LLM_API_KEY=op://mini/mail-core/GATEWAY_DOOR_TOKEN
LLM_MODEL=claude-haiku-5-5
LLM_EFFORT=low
OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4417
endef
export MAIL_CORE_ENV
# argo's CLI token for `argo mail`: the read-only `agent` key (argo reads this template through `secrets-run export` when neither
# MAIL_TOKEN nor MAIL_TOKEN_REF is set). A write asks for the writer key by name, MAIL_TOKEN_REF on that one command (skills/mail).
define MAIL_CORE_CLI_ENV
MAIL_TOKEN=op://mini/mail-core/AGENT_TOKEN
endef
export MAIL_CORE_CLI_ENV
CHECK_SERIAL += door-token-test
.PHONY: door-token-test
door-token-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/door-token.sh $(DOTFILES_DIR)/scripts/door-token.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/door-token.test.sh

.PHONY: mail-core-setup
mail-core-setup: ## Install the mail-core env.tpl and LaunchAgent plist without loading it (mini only)
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — mail-core skipped"; exit 0; fi; \
	ENV_TPL="$(HOME)/.mail-core/env.tpl"; \
	mkdir -p "$(HOME)/.mail-core" || exit 1; \
	if [ "$$(cat "$$ENV_TPL" 2>/dev/null)" != "$$MAIL_CORE_ENV" ]; then \
		( umask 077; printf '%s\n' "$$MAIL_CORE_ENV" > "$$ENV_TPL" ) || exit 1; \
		echo "    ✓ $$ENV_TPL written"; \
	fi; \
	chmod 600 "$$ENV_TPL" || exit 1; \
	CLI_TPL="$(HOME)/.mail-core/cli.env.tpl"; \
	if [ "$$(cat "$$CLI_TPL" 2>/dev/null)" != "$$MAIL_CORE_CLI_ENV" ]; then \
		( umask 077; printf '%s\n' "$$MAIL_CORE_CLI_ENV" > "$$CLI_TPL" ) || exit 1; \
		echo "    ✓ $$CLI_TPL written"; \
	fi; \
	chmod 600 "$$CLI_TPL" || exit 1; \
	bash "$(DOTFILES_DIR)/scripts/door-token.sh" mail-core op://mini/mail-core/GATEWAY_DOOR_TOKEN || \
		echo "    ! mail-core door token not written (see above): setup goes on, the classifier gets 401 until it is"; \
	SRC="$(DOTFILES_DIR)/launchd/$(MAIL_CORE_LABEL).plist.template"; \
	DST="$(LAUNCHAGENTS)/$(MAIL_CORE_LABEL).plist"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	TMP="$$(mktemp)"; \
	sed -e "s|__HOME__|$(HOME)|g" "$$SRC" > "$$TMP" || { rm -f "$$TMP"; exit 1; }; \
	plutil -lint "$$TMP" >/dev/null || { rm -f "$$TMP"; echo "    ✗ the rendered plist is invalid"; exit 1; }; \
	if [ -f "$$DST" ] && diff -q "$$TMP" "$$DST" >/dev/null 2>&1; then \
		rm -f "$$TMP"; echo "    · $(MAIL_CORE_LABEL) (up to date, not loaded by setup)"; \
	else \
		mv "$$TMP" "$$DST"; echo "    ✓ $(MAIL_CORE_LABEL) (installed, not loaded: the argo deploy loads it)"; \
	fi

# The finances service and its three jobs (row ap-fin-dotfiles; the app is argo's apps/finances). The plists are installed
# once and point through ~/.finances/current at apps/finances inside the release: the argo deploy swaps the release, so no
# deploy renders or reloads a job. Not part of `make setup`: it loads the labels, and the argo deploy's first run (row
# ap-fin-deploy) calls it at the cutover; before the release has apps/finances the jobs find no program. A second run with
# unchanged, loaded plists does nothing. No secret is read or written (launch.sh reads them through secrets-run). Mini only.
FINANCES_LABELS := com.jkrumm.finances com.jkrumm.finances-market com.jkrumm.finances-etf com.jkrumm.finances-freshness

.PHONY: finances-setup
finances-setup: ## Install and load the four finances LaunchAgents on the argo release layout (mini only, once)
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — finances skipped"; exit 0; fi; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	GUI="gui/$$(id -u)"; \
	for label in $(FINANCES_LABELS); do \
		DST="$(LAUNCHAGENTS)/$$label.plist"; \
		TMP="$$(mktemp)"; \
		sed -e "s|__HOME__|$(HOME)|g" "$(DOTFILES_DIR)/launchd/$$label.plist.template" > "$$TMP" || { rm -f "$$TMP"; exit 1; }; \
		plutil -lint "$$TMP" >/dev/null || { rm -f "$$TMP"; echo "    ✗ $$label: the rendered plist is invalid"; exit 1; }; \
		if diff -q "$$TMP" "$$DST" >/dev/null 2>&1 && launchctl print "$$GUI/$$label" >/dev/null 2>&1; then \
			rm -f "$$TMP"; echo "    · $$label (up to date)"; continue; fi; \
		launchctl bootout "$$GUI/$$label" 2>/dev/null || true; \
		for _ in $$(seq 40); do launchctl print "$$GUI/$$label" >/dev/null 2>&1 || break; sleep 1; done; \
		if launchctl print "$$GUI/$$label" >/dev/null 2>&1; then \
			rm -f "$$TMP"; echo "    ✗ $$label did not unload, its plist is unchanged"; exit 1; fi; \
		mv "$$TMP" "$$DST" || exit 1; \
		launchctl bootstrap "$$GUI" "$$DST" || { echo "    ✗ $$label: bootstrap failed, run make finances-setup again"; exit 1; }; \
		echo "    ✓ $$label (installed + loaded)"; \
	done

# The `argo` CLI reads this when neither <SERVICE>_TOKEN nor <SERVICE>_TOKEN_REF is set (agent sessions, the door
# check). ARGO_TOKEN is the API's shared bearer; FIN_TOKEN is fin serve's named, write-scoped `cli` token, held alone
# in its own field: rotate it together with the `cli:` entry of finances-service/tokens.
define ARGO_CLI_ENV
ARGO_TOKEN=op://common/api/SECRET
FIN_TOKEN=op://mini/finances-service/cli-token
endef
export ARGO_CLI_ENV

# The inference gateway's door token for caller `argo` (Argo's streaming coach call; own caller so its usage is counted apart from
# mail-core's). The value lives in `op://mini/argo/GATEWAY_DOOR_TOKEN` (`secrets-run put --generate`); this keeps the `argo` line of the
# gateway's door-token file equal to it (scripts/door-token.sh). The gateway reads the file at start: agent-workflows `make deploy`.
ARGO_DOOR_REF := op://mini/argo/GATEWAY_DOOR_TOKEN

.PHONY: argo-door-setup
argo-door-setup: ## Keep the gateway door-token file's `argo` line equal to op://mini/argo/GATEWAY_DOOR_TOKEN (mini only)
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — argo door token skipped"; exit 0; fi; \
	bash "$(DOTFILES_DIR)/scripts/door-token.sh" argo $(ARGO_DOOR_REF) || \
		echo "    ! argo door token not written (see above): setup goes on, the coach call gets 401 until it is"

.PHONY: argo-cli-setup
argo-cli-setup: ## Write the token template the argo CLI reads when no token variable is set (mini only)
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — argo CLI template skipped"; exit 0; fi; \
	CLI_TPL="$(HOME)/.config/argo/cli.env.tpl"; \
	mkdir -p "$(HOME)/.config/argo" && chmod 700 "$(HOME)/.config/argo" || exit 1; \
	if [ "$$(cat "$$CLI_TPL" 2>/dev/null)" != "$$ARGO_CLI_ENV" ]; then \
		( umask 077; printf '%s\n' "$$ARGO_CLI_ENV" > "$$CLI_TPL" ) || exit 1; \
		echo "    ✓ $$CLI_TPL written"; \
	else \
		echo "    · $$CLI_TPL (up to date)"; \
	fi; \
	chmod 600 "$$CLI_TPL"

.PHONY: _setup-gitignore
_setup-gitignore:
	@echo "  Global gitignore..."
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/gitignore_global" \
		DST="$(HOME)/.gitignore_global"
	@git config --global core.excludesfile "~/.gitignore_global"
	@echo "    ✓ git config core.excludesfile"

.PHONY: _setup-ghostty
_setup-ghostty:
	@echo "  Ghostty (One Zinc Dark / One Zinc Light themes)..."
	@mkdir -p $(HOME)/.config/ghostty/themes
	@# Ghostty reads ~/.config/ghostty/config — its own config path, not the
	@# macOS Application Support one an earlier setup used to win precedence
	@# with. If a symlink still points from there into this repo, remove it.
	@_stale="$(HOME)/Library/Application Support/com.mitchellh.ghostty/config"; \
	if [ -L "$$_stale" ] && [ "$$(readlink "$$_stale")" = "$(DOTFILES_DIR)/config/ghostty/config.appsupport" ]; then \
		rm "$$_stale" && echo "    ✓ removed stale config.appsupport symlink"; \
	fi
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/ghostty/config" \
		DST="$(HOME)/.config/ghostty/config"
	@# Themes are COPIED, not symlinked — see the _copy helper's own comment.
	@# one-zinc-{dark,light} are the active pair; basalt-ui-{dark,light} stay
	@# installed as the tracked alternative.
	@$(MAKE) --no-print-directory _copy \
		SRC="$(DOTFILES_DIR)/config/ghostty/themes/one-zinc-light" \
		DST="$(HOME)/.config/ghostty/themes/one-zinc-light"
	@$(MAKE) --no-print-directory _copy \
		SRC="$(DOTFILES_DIR)/config/ghostty/themes/one-zinc-dark" \
		DST="$(HOME)/.config/ghostty/themes/one-zinc-dark"
	@$(MAKE) --no-print-directory _copy \
		SRC="$(DOTFILES_DIR)/config/ghostty/themes/basalt-ui-light" \
		DST="$(HOME)/.config/ghostty/themes/basalt-ui-light"
	@$(MAKE) --no-print-directory _copy \
		SRC="$(DOTFILES_DIR)/config/ghostty/themes/basalt-ui-dark" \
		DST="$(HOME)/.config/ghostty/themes/basalt-ui-dark"
	@# Retire superseded theme files an earlier `make setup` installed. Both the
	@# hand-authored one-{dark,light} and the zinc-{dark,light} pair (whose
	@# near-black #09090b background this replaces) are gone as of 2026-07-27.
	@for old in ayu-mirage basalt-ui one-dark one-light zinc-dark zinc-light; do \
		if [ -f "$(HOME)/.config/ghostty/themes/$$old" ] && [ ! -L "$(HOME)/.config/ghostty/themes/$$old" ]; then \
			mv "$(HOME)/.config/ghostty/themes/$$old" "$(HOME)/.config/ghostty/themes/$$old.bak"; \
			echo "    ✓ backed up old $$old theme"; \
		fi; \
	done

.PHONY: _setup-browser
_setup-browser:
	@echo "  Chrome DevTools MCP (on demand via agents/browser.md, not a session server)..."
	@# The server is declared inline in the `browser` subagent and lives only while it runs. A
	@# user-scope registration starts an npx + node pair in every session, so drop any left over.
	@$(CLAUDE_EACH_ACCOUNT) $(CLAUDE_MKDIR) claude mcp remove chrome-devtools --scope user >/dev/null 2>&1 || true; $(CLAUDE_EACH_END)
	@# A project-local registration (projects[<dir>].mcpServers in .claude.json) is invisible to the user-scope
	@# remove above: every session in that project, worktrees included, then starts the pair.
	@$(CLAUDE_EACH_ACCOUNT) $(CLAUDE_CLEAN_PROJECT_MCP) $(CLAUDE_EACH_END)
	@echo "    ✓ chrome-devtools MCP not registered per session (use via /browse)"

.PHONY: _setup-opencode
_setup-opencode:
	@echo "  OpenCode (pinned build + opencode/opencode-safe shims, from agent-workflows)..."
	@# The agent-gateway MCP server is gone; drop its stale user-scope registration on machines
	@# that have not re-run setup since. Idempotent.
	@$(CLAUDE_EACH_ACCOUNT) claude mcp remove agent-gateway --scope user 2>/dev/null || true; $(CLAUDE_EACH_END)
	@if [ -d "$(SOURCEROOT)/agent-workflows" ]; then \
		$(MAKE) --no-print-directory -C "$(SOURCEROOT)/agent-workflows" install-opencode \
			|| echo "    ✗ agent-workflows install-opencode failed — setup continues; rerun 'make install-opencode' there"; \
	else \
		echo "    · agent-workflows not cloned at $(SOURCEROOT)/agent-workflows — skipping"; \
	fi

.PHONY: _setup-colima
_setup-colima:
	@echo "  Colima (Docker runtime — replaces OrbStack/Docker Desktop)..."
	@# colima + docker CLI + Compose plugin + credential helper (osxkeychain) + lazydocker
	@# TUI all ship from the Brewfile (_setup-packages). docker-credential-helper provides
	@# docker-credential-osxkeychain, which the CLI needs because ~/.docker/config.json sets
	@# "credsStore": "osxkeychain" (OrbStack used to supply this binary). This step wires the
	@# Compose plugin path, creates the VM, and installs the socket LaunchDaemon.
	@echo "    ✓ colima $$(colima version 2>/dev/null | head -1 | sed 's/colima version //') · docker $$(docker --version 2>/dev/null | sed 's/Docker version //;s/,.*//')"
	@# Wire the Compose plugin into the docker CLI search path (idempotent).
	@mkdir -p "$(HOME)/.docker"
	@[ -f "$(HOME)/.docker/config.json" ] || echo '{}' > "$(HOME)/.docker/config.json"
	@if jq -e '.cliPluginsExtraDirs | index("$(BREW_PREFIX)/lib/docker/cli-plugins")' "$(HOME)/.docker/config.json" >/dev/null 2>&1; then \
		echo "    · compose plugin path (ok)"; \
	else \
		tmp=$$(mktemp); \
		jq '.cliPluginsExtraDirs = ((.cliPluginsExtraDirs // []) + ["$(BREW_PREFIX)/lib/docker/cli-plugins"] | unique)' \
			"$(HOME)/.docker/config.json" > "$$tmp" && mv "$$tmp" "$(HOME)/.docker/config.json"; \
		echo "    ✓ compose plugin path added to ~/.docker/config.json"; \
	fi
	@# Create the VM with our config if it doesn't exist yet (sized via COLIMA_* vars),
	@# then hand it off to the brew service to manage.
	@if [ -f "$(HOME)/.colima/default/colima.yaml" ]; then \
		echo "    · colima VM config (ok)"; \
	else \
		echo "    Creating colima VM ($(COLIMA_CPU) CPU / $(COLIMA_MEMORY)GB / $(COLIMA_DISK)GB, vz+rosetta)..."; \
		colima start --vm-type vz --vz-rosetta --mount-type virtiofs \
			--cpu $(COLIMA_CPU) --memory $(COLIMA_MEMORY) --disk $(COLIMA_DISK) >/dev/null 2>&1 \
			&& colima stop >/dev/null 2>&1 \
			&& echo "    ✓ colima VM created" \
			|| echo "    ✗ colima create failed — run: make colima-start"; \
	fi
	@# The resolver is derived at every start (after-boot provision step), so a recreated VM has it too.
	@if [ -f "$(HOME)/.colima/default/colima.yaml" ]; then \
		echo "    · colima resolver step: $$(bash $(DOTFILES_DIR)/colima/apply-provision.sh "$(HOME)/.colima/default/colima.yaml" $(DOTFILES_DIR)/colima/vm-dns-guest.sh) (applies at the next start)"; \
	fi
	@# The mini runs no Docker VM (colima/docker-ondemand.py answers instead); elsewhere the brew service keeps it up.
	@if [ "$(SECRETS_BACKEND)" = "cache" ]; then \
		$(MAKE) --no-print-directory _docker-ondemand-setup; \
	else \
		if brew services list 2>/dev/null | grep -E '^colima' | grep -q started; then \
			echo "    · colima service (started, auto-starts at login)"; \
		else \
			brew services start colima >/dev/null 2>&1 \
				&& echo "    ✓ colima service started (auto-starts at login)" \
				|| echo "    ✗ colima service failed — run: brew services start colima"; \
		fi; \
		$(MAKE) --no-print-directory _colima-supervise; \
	fi
	@# Pin the docker CLI to the colima context (persists across reboots).
	@tmp=$$(mktemp); jq '.currentContext = "colima"' "$(HOME)/.docker/config.json" > "$$tmp" \
		&& mv "$$tmp" "$(HOME)/.docker/config.json"
	@echo "    · docker context → colima"
	@# Maintain /var/run/docker.sock → colima socket via a root LaunchDaemon (what
	@# OrbStack's privileged helper did). Single mechanism covering every default-
	@# socket consumer: docker CLI, Raycast Docker extension (sanitizes env, so
	@# DOCKER_HOST/context can't reach it), IDEs, Testcontainers. Needs root only to change.
	@bash $(DOTFILES_DIR)/scripts/colima-socket.sh $(DOTFILES_DIR)/colima/com.colima.docker-socket.plist.template $(HOME)
	@# Migration aid: if OrbStack is still installed, Colima now drives Docker but OrbStack
	@# lingers (and its stale /usr/local/bin/docker symlink shadows brew's). Don't auto-remove
	@# here — the Mac Mini may hold live containers. Flag it; remove via `make orbstack-remove`.
	@brew list --cask orbstack >/dev/null 2>&1 \
		&& echo "    ! OrbStack still installed — migrate any containers, then run: make orbstack-remove" \
		|| true

# Fallback reporter for the root brew services above. `sudo brew services` fails
# whenever sudo can't prompt — but the daemon is almost always already loaded and
# healthy from an earlier run, so re-registration failing is not a broken service.
# Assert the end state rather than the mechanism: an already-healthy daemon reads ·,
# only a genuinely dead one reads ✗. Printing ✗ for the benign case trains you to
# ignore ✗. `launchctl print` needs no sudo.

# Long-running daemons (caddy, dnsmasq): the product is the process itself.
# Takes SERVICE (the brew service NAME), not a label — the label differs by
# Homebrew generation (homebrew.mxcl.<name> vs sh.brew.<name>) and this is the
# one place that has to know. An unresolvable plist is reported as its own
# state: on a system daemon that means brew never registered it here, which is
# a different fix from "registered but not running".
.PHONY: _daemon-running-or-fail
_daemon-running-or-fail:
	@LABEL=$$($(BREW_SERVICE) label $(SERVICE) system 2>/dev/null); \
	if [ -z "$$LABEL" ]; then \
		echo "    ✗ $(NAME) failed — no $(SERVICE) plist in /Library/LaunchDaemons under either name; check: $(HINT)"; \
	elif launchctl print "system/$$LABEL" 2>/dev/null | grep -qE '^[[:space:]]*state = running'; then \
		echo "    · $(NAME) (already running — re-registration skipped)"; \
	else \
		echo "    ✗ $(NAME) failed — check: $(HINT)"; \
	fi

# Copy (not symlink) — Ghostty ignores symlinked theme files
.PHONY: _copy
_copy:
	@if [ -f "$(DST)" ] && cmp -s "$(SRC)" "$(DST)"; then \
		echo "    · $(notdir $(DST)) (ok)"; \
	else \
		cp "$(SRC)" "$(DST)"; \
		echo "    ✓ $(notdir $(DST)) (copied)"; \
	fi

.PHONY: _link
_link:
	@if [ -L "$(DST)" ] && [ "$$(readlink $(DST))" = "$(SRC)" ]; then \
		echo "    · $(notdir $(DST)) (ok)"; \
	else \
		if [ -e "$(DST)" ] && [ ! -L "$(DST)" ]; then \
			echo "    Backing up $(DST) → $(DST).bak"; \
			mv "$(DST)" "$(DST).bak"; \
		fi; \
		ln -sfn "$(SRC)" "$(DST)"; \
		echo "    ✓ $(notdir $(DST))"; \
	fi

# ============================================================================
# Status
# ============================================================================

.PHONY: status
status:
	@echo ""
	@echo "  Prerequisites"
	@[ -d "/Applications/1Password.app" ] || [ -d "$(HOME)/Applications/1Password.app" ] \
		&& echo "    ✓ 1Password app" || echo "    ✗ 1Password app [not installed]"
	@command -v op >/dev/null 2>&1 && echo "    ✓ op CLI" || echo "    ✗ op CLI [not installed]"
	@command -v brew >/dev/null 2>&1 && echo "    ✓ brew" || echo "    ✗ brew [not installed — run make setup]"
	@command -v claude >/dev/null 2>&1 && echo "    ✓ claude" || echo "    ✗ claude [not installed — run make setup]"
	@echo ""
	@echo "  Symlink health:"
	@echo ""
	@echo "  Config"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/CLAUDE.md"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.zshrc"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.zsh/conf.d"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.gitconfig"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.gitconfig-personal"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.gitconfig-work"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.config/starship.toml"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.config/opencode/opencode.json"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.config/opencode/tui.json"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.config/opencode/themes"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.config/opencode/plugins/claude-hooks.js"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.config/opencode/plugins/claude-guards.js"
	@echo "  1Password (personal account)"
	@if bash $(DOTFILES_DIR)/scripts/lib/op-signed-in.sh tkrumm; then \
		echo "    ✓ op session active ($$(op account get --account tkrumm --format=json 2>/dev/null | jq -r '.email // .name // "unknown"'))"; \
	else \
		echo "    ✗ 1Password locked or unavailable [unlock the desktop app]"; \
	fi
	@echo "    · ANTHROPIC_API_KEY not exported (Claude Code uses subscription)"
	@echo "  Agent SDK Keys"
	@security find-generic-password -s claude-sdk-api-key -w >/dev/null 2>&1 \
		&& echo "    ✓ CLAUDE_SDK_API_KEY (Keychain)" \
		|| echo "    ✗ CLAUDE_SDK_API_KEY [not cached — run make setup]"
	@security find-generic-password -s claude-sdk-base-url -w >/dev/null 2>&1 \
		&& echo "    ✓ CLAUDE_SDK_BASE_URL (Keychain)" \
		|| echo "    ✗ CLAUDE_SDK_BASE_URL [not cached — run make setup]"
	@echo "  Rules"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/rules"
	@echo "  Agents"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/agents"
	@echo "  Output styles"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/output-styles"
	@# The style file existing is not the same as it being ACTIVE — a style is only
	@# applied when settings.json names it, and the jq-merge preserves live keys that
	@# the template also sets, so a stale live value survives silently.
	@_s=$$(jq -r '.outputStyle // "unset"' "$(CLAUDE_DIR)/settings.json" 2>/dev/null); \
		[ "$$_s" = "Direct" ] \
			&& echo "    ✓ outputStyle = Direct (active)" \
			|| echo "    ✗ outputStyle = $$_s [expected Direct — set it in ~/.claude/settings.json]"
	@echo "  Settings"
	@if [ -f "$(CLAUDE_DIR)/settings.json" ]; then \
		echo "    ✓ settings.json (hooks + statusline wired)"; \
	else \
		echo "    ✗ settings.json MISSING — run make setup"; \
	fi
	@echo "  Hooks"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/session-env.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/hc-session-label.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/hermes-notify.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/bash-guard.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/protect-branches.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/docker-makefile.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/broad-kill-guard.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/review-bypass-guard.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/herdr-core-guard.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/launchd-env-guard.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/test-slot.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/permission-allow.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/machine-role.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/model-discipline.ts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/hooks/iu-model-guard.ts"
	@echo "  Scripts"
	@$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/statusline.sh"
	@echo "  Gitignore"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.gitignore_global"
	@echo "  Ghostty"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.config/ghostty/config"
	@# The ACTIVE pair first — status previously verified only the tracked
	@# alternative, so a missing one-zinc theme (the thing both terminals
	@# actually render) would have reported clean.
	@$(MAKE) --no-print-directory _check-copy \
		SRC="$(DOTFILES_DIR)/config/ghostty/themes/one-zinc-light" \
		DST="$(HOME)/.config/ghostty/themes/one-zinc-light"
	@$(MAKE) --no-print-directory _check-copy \
		SRC="$(DOTFILES_DIR)/config/ghostty/themes/one-zinc-dark" \
		DST="$(HOME)/.config/ghostty/themes/one-zinc-dark"
	@$(MAKE) --no-print-directory _check-copy \
		SRC="$(DOTFILES_DIR)/config/ghostty/themes/basalt-ui-light" \
		DST="$(HOME)/.config/ghostty/themes/basalt-ui-light"
	@$(MAKE) --no-print-directory _check-copy \
		SRC="$(DOTFILES_DIR)/config/ghostty/themes/basalt-ui-dark" \
		DST="$(HOME)/.config/ghostty/themes/basalt-ui-dark"
	@[ -d "/Applications/Ghostty.app" ] \
		&& echo "    ✓ Ghostty.app" \
		|| echo "    · Ghostty.app [not installed — brew bundle install]"
	@echo "  Skills ($(shell ls -d $(DOTFILES_DIR)/skills/*/ | wc -l | xargs) — global)"
	@for skill in $(DOTFILES_DIR)/skills/*/; do \
		name=$$(basename "$$skill"); \
		$(MAKE) --no-print-directory _check DST="$(CLAUDE_DIR)/skills/$$name"; \
	done
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.local/bin/imgcli"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.local/bin/cargo-target-seed"
	@echo "  Tools"
	@for tool in jq gh fzf zoxide wtp fnm bun uv age fallow; do \
		command -v $$tool >/dev/null 2>&1 \
			&& echo "    ✓ $$tool" \
			|| echo "    ✗ $$tool [not installed — run make setup]"; \
	done
	@echo "  Caddy + dnsmasq"
	@brew list caddy &>/dev/null && echo "    ✓ caddy" || echo "    ✗ caddy [not installed — run make setup]"
	@$(MAKE) --no-print-directory _check DST="$(BREW_PREFIX)/etc/Caddyfile"
	@pgrep -x caddy >/dev/null && echo "    ✓ caddy service running" || echo "    ✗ caddy service [not running — run: sudo brew services start caddy]"
	@security dump-trust-settings -d 2>/dev/null | grep -q "Caddy" \
		&& echo "    ✓ Caddy CA trusted" || echo "    ✗ Caddy CA [not trusted — run: make setup]"
	@brew list dnsmasq &>/dev/null && echo "    ✓ dnsmasq" || echo "    ✗ dnsmasq [not installed — run make setup]"
	@[ -f /etc/resolver/test ] && echo "    ✓ /etc/resolver/test" || echo "    ✗ /etc/resolver/test [missing — run make setup]"
	@pgrep -x dnsmasq >/dev/null && echo "    ✓ dnsmasq service running" || echo "    ✗ dnsmasq service [not running — run: sudo brew services start dnsmasq]"
	@brew list sleepwatcher &>/dev/null && echo "    ✓ sleepwatcher" || echo "    ✗ sleepwatcher [not installed — run make setup]"
	@brew services list | grep sleepwatcher | grep -q started && echo "    ✓ sleepwatcher service started" || echo "    ✗ sleepwatcher service [not started — run make setup]"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.wakeup"
	@echo "  Browser debugging"
	@$(CLAUDE_EACH_ACCOUNT) a="$${CLAUDE_CONFIG_DIR:-default account}"; if claude mcp list 2>/dev/null | grep -q "chrome-devtools"; then echo "    ✗ chrome-devtools MCP still registered for $$a [starts in every session — run make setup]"; else echo "    ✓ chrome-devtools MCP not session-registered ($$a)"; fi; $(CLAUDE_EACH_END)
	@$(CLAUDE_EACH_ACCOUNT) $(CLAUDE_CHECK_PROJECT_MCP) $(CLAUDE_EACH_END)
	@! grep -q '^mcpServers:' "$(DOTFILES_DIR)/agents/browser.md" && echo "    ✓ browser agent declares no MCP server" || echo "    ✗ agents/browser.md declares an MCP server again — use the chrome-devtools CLI (docs/browser.md)"
	@echo "  Colima (Docker runtime)"
	@for tool in colima docker lazydocker; do \
		command -v $$tool >/dev/null 2>&1 \
			&& echo "    ✓ $$tool" \
			|| echo "    ✗ $$tool [not installed — run make setup]"; \
	done
	@docker compose version >/dev/null 2>&1 \
		&& echo "    ✓ docker compose plugin" \
		|| echo "    ✗ docker compose plugin [run make setup]"
	@if [ "$(SECRETS_BACKEND)" = "cache" ]; then \
		out=$$(/usr/bin/python3 $(DOTFILES_DIR)/colima/docker-ondemand.py check) \
			&& echo "    ✓ $$out (started by hand only)" \
			|| echo "    ✗ $$out"; \
	else \
		brew services list 2>/dev/null | grep -E '^colima' | grep -q started \
			&& echo "    ✓ colima service (auto-starts at login)" \
			|| echo "    ✗ colima service [not started — run: make colima-start]"; \
		colima status >/dev/null 2>&1 \
			&& echo "    ✓ colima VM running" \
			|| echo "    ✗ colima VM [not running — run: make colima-start]"; \
	fi
	@echo "  usage-tracker"
	@if [ ! -f "$(SOURCEROOT)/usage-tracker/package.json" ]; then \
		echo "    · usage-tracker not cloned — skipping"; \
	elif launchctl list 2>/dev/null | grep -q "com.jkrumm.usage-tracker"; then \
		echo "    ✓ ingest LaunchAgent loaded (com.jkrumm.usage-tracker)"; \
	else \
		echo "    ✗ ingest LaunchAgent [not loaded — run make setup]"; \
	fi
	@echo "  Secrets (headless SOPS+age cache)"
	@command -v sops >/dev/null 2>&1 && echo "    ✓ sops" || echo "    ✗ sops [not installed — run make setup]"
	@command -v varlock >/dev/null 2>&1 && echo "    ✓ varlock" || echo "    ✗ varlock [not installed — run make setup]"
	@$(MAKE) --no-print-directory _check DST="$(HOME)/.local/bin/secrets-run"
	@if [ -f "$(HOME)/.config/secrets/backend" ]; then \
		BACKEND=$$(cat "$(HOME)/.config/secrets/backend"); \
		echo "    · backend marker: $$BACKEND"; \
		if [ "$$BACKEND" = "cache" ]; then \
			if [ -f "$(HOME)/.config/sops/age/keys.txt" ]; then \
				PERMS=$$(stat -f "%OLp" "$(HOME)/.config/sops/age/keys.txt" 2>/dev/null); \
				if [ "$$PERMS" = "600" ]; then \
					echo "    ✓ age key (0600)"; \
				else \
					echo "    ✗ age key [permissions $$PERMS, expected 0600 — chmod 600 ~/.config/sops/age/keys.txt]"; \
				fi; \
			else \
				echo "    ✗ age key [missing — run make secrets-backend-cache]"; \
			fi; \
			if [ -f "$(SECRETS_PRIVATE_REPO)/cache/secrets.enc.json" ]; then \
				AGE_DAYS=$$(( ( $$(date +%s) - $$(stat -f %m "$(SECRETS_PRIVATE_REPO)/cache/secrets.enc.json") ) / 86400 )); \
				echo "    · cache/secrets.enc.json (~$${AGE_DAYS}d old)"; \
			else \
				echo "    · no cache yet at $(SECRETS_PRIVATE_REPO)/cache — run make secrets-seed"; \
			fi; \
		fi; \
	else \
		echo "    ✗ backend marker [missing — run make setup]"; \
	fi
	@echo ""
	@echo "  Doctor"
# Non-fatal on purpose: `status` is a report, not a gate, and a findings exit
# would mask every section after it. Surfaced HERE because a dedicated target
# nobody knows to run is how two agents once accumulated 40,000 failed spawns
# unseen.
	@bash $(DOTFILES_DIR)/scripts/doctor.sh --local 2>&1 | sed 's/^/  /' || true
	@echo ""

.PHONY: _check
_check:
	@if [ -L "$(DST)" ] && [ -e "$(DST)" ]; then \
		echo "    ✓ $(notdir $(DST))"; \
	elif [ -L "$(DST)" ]; then \
		echo "    ✗ $(notdir $(DST)) [BROKEN]"; \
	elif [ -e "$(DST)" ]; then \
		echo "    ✗ $(notdir $(DST)) [real file — run make setup]"; \
	else \
		echo "    ✗ $(notdir $(DST)) [missing — run make setup]"; \
	fi

# Check for copied (not symlinked) files — used for Ghostty theme files
.PHONY: _check-copy
_check-copy:
	@if [ -f "$(DST)" ] && ! [ -L "$(DST)" ] && cmp -s "$(SRC)" "$(DST)"; then \
		echo "    ✓ $(notdir $(DST)) (copy)"; \
	elif [ -f "$(DST)" ] && ! [ -L "$(DST)" ]; then \
		echo "    ✗ $(notdir $(DST)) [stale copy — run make setup]"; \
	else \
		echo "    ✗ $(notdir $(DST)) [missing — run make setup]"; \
	fi

# ============================================================================
# GitHub Config — apply branch protection + merge settings to all repos
# ============================================================================

.PHONY: github-config
github-config:
	@chmod +x $(DOTFILES_DIR)/scripts/github-config.sh
	@$(DOTFILES_DIR)/scripts/github-config.sh

# Writes only what adds or strengthens protection; skips (exit 3) any repo it would loosen.
# A factory session gets this mode from plain `make github-config` too.
.PHONY: github-config-tighten
github-config-tighten:
	@chmod +x $(DOTFILES_DIR)/scripts/github-config.sh
	@$(DOTFILES_DIR)/scripts/github-config.sh --tighten-only

.PHONY: github-config-dry
github-config-dry:
	@chmod +x $(DOTFILES_DIR)/scripts/github-config.sh
	@DRY_RUN=1 $(DOTFILES_DIR)/scripts/github-config.sh

# ============================================================================
# Colima — Docker runtime VM management (replaces OrbStack/Docker Desktop)
# ============================================================================
# Resources via COLIMA_CPU / COLIMA_MEMORY / COLIMA_DISK (see top of file).
# Always-on via brew service (RunAtLoad + KeepAlive) — manage with these targets.
# Never bare `colima stop` (KeepAlive relaunches it) and never
# `brew services restart colima`: brew REGENERATES the stock plist and
# bootstraps THAT, so a repaired file never reaches launchd — launchctl keeps
# running `colima start -f` with the inverted KeepAlive while the file on disk
# looks converged. The only reload that re-reads the file is bootout +
# bootstrap (kickstart -k does not), which is what _colima-rearm does.
# GUI: Raycast "Manage Docker" extension + `lazydocker` TUI.

# The mini runs no Docker VM. The daemon owns ~/.colima/default/docker.sock first, so it takes over a running VM, and only
# then does the always-on brew service go (that stops the VM).
.PHONY: _docker-ondemand-setup
_docker-ondemand-setup:
	@mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.docker-ondemand" PLIST_DIR="$(DOTFILES_DIR)/colima"
	@if [ -n "$$($(BREW_SERVICE) plist colima 2>/dev/null)" ]; then \
		brew services stop colima >/dev/null 2>&1 \
			&& echo "    ✓ always-on colima service removed (the mini runs no Docker VM)" \
			|| { echo "    ✗ brew services stop colima failed"; exit 1; }; \
	fi

# The one way the VM starts on the mini: by hand.
.PHONY: _docker-vm-start
_docker-vm-start: _docker-ondemand-setup
	@/usr/bin/python3 $(DOTFILES_DIR)/colima/docker-ondemand.py start

.PHONY: colima-ondemand-test
colima-ondemand-test: ## The mini's docker socket daemon (colima/docker-ondemand.py) against a fake colima
	@/usr/bin/python3 $(DOTFILES_DIR)/colima/docker-ondemand.test.py

.PHONY: colima-start
colima-start:
	@if [ "$(SECRETS_BACKEND)" = "cache" ]; then $(MAKE) --no-print-directory _docker-vm-start; else $(MAKE) --no-print-directory _colima-service-start; fi

.PHONY: _colima-service-start
_colima-service-start:
	@if [ -z "$$($(BREW_SERVICE) plist colima 2>/dev/null)" ]; then \
		brew services start colima >/dev/null 2>&1 || true; \
	fi
	@$(MAKE) --no-print-directory _colima-supervise
	@$(MAKE) --no-print-directory _colima-rearm

.PHONY: colima-stop
colima-stop:
	@if [ "$(SECRETS_BACKEND)" = "cache" ]; then colima stop; else brew services stop colima; fi

# Apply current COLIMA_CPU/MEMORY to the persisted config, converge the plist,
# then bootout + bootstrap so launchd runs the converged definition. Restarts
# the VM and every container on it, by design. (Disk only grows via recreate.)
.PHONY: colima-restart
colima-restart:
	@if [ -f "$(HOME)/.colima/default/colima.yaml" ]; then \
		sed -i '' 's/^cpu: .*/cpu: $(COLIMA_CPU)/; s/^memory: .*/memory: $(COLIMA_MEMORY)/' \
			"$(HOME)/.colima/default/colima.yaml"; \
		if [ "$(SECRETS_BACKEND)" != op ]; then \
			echo "    mounts: $$(bash $(DOTFILES_DIR)/colima/apply-mounts.sh "$(HOME)/.colima/default/colima.yaml" $(DOTFILES_DIR)/colima/mounts.mini.txt) (colima/mounts.mini.txt)"; \
		fi; \
		echo "    resolver step: $$(bash $(DOTFILES_DIR)/colima/apply-provision.sh "$(HOME)/.colima/default/colima.yaml" $(DOTFILES_DIR)/colima/vm-dns-guest.sh) (colima/vm-dns-guest.sh)"; \
	fi
	@if [ "$(SECRETS_BACKEND)" = "cache" ]; then \
		colima stop >/dev/null 2>&1 || true; \
		$(MAKE) --no-print-directory _docker-vm-start; \
	else \
		if [ -z "$$($(BREW_SERVICE) plist colima 2>/dev/null)" ]; then \
			brew services start colima >/dev/null 2>&1 || true; \
		fi; \
		$(MAKE) --no-print-directory _colima-supervise; \
		$(MAKE) --no-print-directory _colima-rearm FORCE=1; \
	fi

# Make launchd run the converged plist: bootout the loaded job, wait for the
# label to disappear, bootstrap the file. Idempotent unless FORCE=1 — if launchd
# already holds the wrapper as its program there is nothing to re-arm and the
# VM is left alone. Bouncing means a Docker outage of ~30s, so this is reached
# only from colima-start / colima-restart, never from `make setup`.
.PHONY: _colima-rearm
_colima-rearm:
	@PLIST=$$($(BREW_SERVICE) plist colima 2>/dev/null); \
	TARGET=$$($(BREW_SERVICE) target colima 2>/dev/null); \
	WRAP="$(DOTFILES_DIR)/colima/colima-start.sh"; \
	if [ -z "$$PLIST" ] || [ -z "$$TARGET" ]; then \
		echo "  ✗ no colima plist under either name (sh.brew.colima / homebrew.mxcl.colima) — nothing to bootstrap"; exit 1; \
	fi; \
	LOADED=$$(launchctl print "$$TARGET" 2>/dev/null | awk -F' = ' '/^[[:space:]]*program = /{ print $$2; exit }'); \
	if [ "$(FORCE)" != "1" ] && [ "$$LOADED" = "$$WRAP" ]; then \
		echo "    · launchd already runs the supervised job — not bouncing the VM"; exit 0; \
	fi; \
	echo "    Re-arming launchd (bootout + bootstrap — the VM and every container restart)..."; \
	launchctl bootout "$$TARGET" 2>/dev/null || true; \
	i=0; while launchctl print "$$TARGET" >/dev/null 2>&1; do \
		i=$$((i+1)); [ $$i -gt 60 ] && { echo "  ✗ old colima job never went away"; exit 1; }; \
		sleep 0.5; \
	done; \
	launchctl bootstrap "gui/$$(id -u)" "$$PLIST" || { echo "  ✗ bootstrap failed"; exit 1; }; \
	LOADED=$$(launchctl print "$$TARGET" 2>/dev/null | awk -F' = ' '/^[[:space:]]*program = /{ print $$2; exit }'); \
	if [ "$$LOADED" = "$$WRAP" ]; then \
		echo "    ✓ launchd runs $${WRAP##*/} from $${PLIST##*/}"; \
	else \
		echo "  ✗ launchd loaded '$${LOADED:-nothing}' instead of the wrapper"; exit 1; \
	fi

# Converge colima's brew-service plist onto the supervised shape. Called after
# every brew-services operation above AND from _setup-colima, because BREW
# REGENERATES THAT PLIST from the formula's `service` block on every
# start/restart and on every upgrade — a hand-edit alone reverts silently, with
# nothing in any log.
#
# The plist is RESOLVED, never spelled: Homebrew 6 writes `sh.brew.colima.plist`
# and deletes `homebrew.mxcl.colima.plist` on the next start/restart. Hardcoding
# the old name made this step print "absent — nothing to supervise" and exit 0
# over a freshly written STOCK plist — the exact inverted KeepAlive this target
# exists to repair, reported green. See scripts/lib/brew-service.sh.
#
# Two changes, both load-bearing:
#
#   KeepAlive  { SuccessfulExit => true }  ->  true
#       Homebrew's version restarts the job only on a ZERO exit. `colima start
#       -f` runs the VM in the foreground, so exit 0 means "shut down cleanly"
#       and non-zero means "failed to start" — the condition is inverted
#       against what you want. A dirty Lima image after an unclean shutdown
#       therefore leaves Docker down until a human logs in, with nothing
#       checking `docker info`. `{ Crashed => true }` does NOT fix it: launchd's
#       Crashed means death by SIGNAL, not a non-zero exit.
#
#   ProgramArguments  colima start -f  ->  colima/colima-start.sh
#       Bare KeepAlive on its own turns a persistently broken image into a full
#       Lima VM boot attempt every 10s forever. The wrapper bounds that to N
#       fast attempts then a cool-off, and never latches off permanently.
#
# Deliberately does NOT kickstart. Reloading bounces the VM and every container
# on it, and this target is reached from `make setup` — a setup run that
# silently takes Docker down for a minute is the surprise makefile-conventions.md
# exists to prevent. The file is always correct after this; it takes effect at
# the next start, which for a boot-path fix is exactly when it matters.
# `make colima-status` reports whether the running job is the supervised one.
.PHONY: _colima-supervise
_colima-supervise:
	@PLIST=$$($(BREW_SERVICE) plist colima 2>/dev/null); \
	WRAP="$(DOTFILES_DIR)/colima/colima-start.sh"; \
	if [ -z "$$PLIST" ]; then \
		if brew services info colima --json 2>/dev/null | grep -q '"loaded": *true'; then \
			echo "  ✗ colima is a LOADED brew service with NO plist under either name"; \
			echo "    looked for: $(LAUNCHAGENTS)/sh.brew.colima.plist"; \
			echo "                $(LAUNCHAGENTS)/homebrew.mxcl.colima.plist"; \
			echo "    The boot path cannot be converged, so it is DISARMED — never report this green."; \
			echo "    ↳ brew services info colima --json"; \
			exit 1; \
		fi; \
		echo "    · colima brew service not registered here — nothing to supervise"; \
	elif [ "$$(/usr/libexec/PlistBuddy -c 'Print :KeepAlive' "$$PLIST" 2>/dev/null)" = "true" ] \
	  && [ "$$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$$PLIST" 2>/dev/null)" = "$$WRAP" ]; then \
		echo "    · colima supervisor (ok)"; \
	else \
		chmod +x "$$WRAP"; \
		/usr/libexec/PlistBuddy -c 'Delete :KeepAlive' "$$PLIST" >/dev/null 2>&1 || true; \
		/usr/libexec/PlistBuddy -c 'Add :KeepAlive bool true' "$$PLIST" >/dev/null; \
		/usr/libexec/PlistBuddy -c 'Delete :ProgramArguments' "$$PLIST" >/dev/null 2>&1 || true; \
		/usr/libexec/PlistBuddy -c 'Add :ProgramArguments array' "$$PLIST" >/dev/null; \
		/usr/libexec/PlistBuddy -c "Add :ProgramArguments:0 string $$WRAP" "$$PLIST" >/dev/null; \
		plutil -lint "$$PLIST" >/dev/null || { echo "  ✗ colima plist is malformed after edit"; exit 1; }; \
		echo "    ✓ colima supervisor pinned (bare KeepAlive + bounded-retry wrapper)"; \
		TARGET=$$($(BREW_SERVICE) target colima 2>/dev/null); \
		LOADED=$$(launchctl print "$$TARGET" 2>/dev/null | awk -F' = ' '/^[[:space:]]*program = /{ print $$2; exit }'); \
		if [ -n "$$LOADED" ] && [ "$$LOADED" != "$$WRAP" ]; then \
			echo "      ! launchd still runs the STOCK definition ($$LOADED) — the file is fixed, the loaded job is not"; \
			echo "      ↳ make colima-restart   (bootout + bootstrap; restarts the VM — never 'brew services restart', it regenerates the stock plist)"; \
		else \
			echo "      ↳ active at next boot; 'make colima-restart' re-arms it now (restarts the VM)"; \
		fi; \
	fi

# The mini's one Postgres, as code: config/postgres/cluster.yaml, docs/postgres.md.
# PG_ARGS passes flags through (`PG_ARGS="--port 5433"` before the cutover; `--config FILE` for
# another server's declaration, docs/postgres.md §A second server).
PG_ARGS ?=
.PHONY: pg-plan pg-apply pg-top-statements pg-fresh-build pg-rollback-drill pg-cutover pg-process-type pg-process-type-test
pg-process-type: ## Pin ProcessType Interactive in Postgres's brew plist (brew rewrites it on restart/upgrade; file only, never reloads)
	@bash $(DOTFILES_DIR)/scripts/pg-process-type.sh converge

pg-process-type-test: ## Hermetic proof of the Postgres ProcessType converge (scratch plist dir, stub launchctl)
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/pg-process-type.sh $(DOTFILES_DIR)/scripts/pg-process-type.test.sh
	@bash $(DOTFILES_DIR)/scripts/pg-process-type.test.sh

pg-plan: ## What pg-apply would change on the one Postgres (no secrets shown)
	@bun $(DOTFILES_DIR)/scripts/pg-cluster.ts plan $(PG_ARGS)

pg-apply: ## Converge the one Postgres onto config/postgres/cluster.yaml (idempotent)
	@bun $(DOTFILES_DIR)/scripts/pg-cluster.ts apply $(PG_ARGS)

pg-top-statements: ## The three slowest statements per database over the last week, from pg_stat_statements (reads the server only)
	@bun $(DOTFILES_DIR)/scripts/pg-top-statements.ts

pg-fresh-build: ## Prove the declaration: a scratch cluster from it plus a restore of every database equals the live ones
	@$(DOTFILES_DIR)/scripts/pg-cutover.sh fresh-build

pg-rollback-drill: ## Cutover's stop-and-switch with an injected failure, so the rollback runs (detached; drains the queue)
	@$(DOTFILES_DIR)/scripts/pg-cutover.sh rollback-drill --detach

pg-cutover: ## The move onto the one Postgres (detached; drains the queue, rolls back on any failure)
	@$(DOTFILES_DIR)/scripts/pg-cutover.sh cutover --detach

.PHONY: colima-status
colima-status:
	@if [ "$(SECRETS_BACKEND)" = "cache" ]; then /usr/bin/python3 $(DOTFILES_DIR)/colima/docker-ondemand.py check; colima list; else $(MAKE) --no-print-directory _colima-service-status; fi

.PHONY: _colima-service-status
_colima-service-status:
	@brew services list | grep -E '^colima' || echo "  colima service: not registered"
	@colima status
	@# Assert the boot path, not just the running VM. `brew upgrade colima` and
	@# every `brew services start/restart` rewrite the plist back to Homebrew's
	@# inverted `KeepAlive { SuccessfulExit = true }`, and NOTHING errors when
	@# that happens — the VM keeps running fine and only the next failed start
	@# goes unretried. See _colima-supervise.
	@PLIST=$$($(BREW_SERVICE) plist colima 2>/dev/null); \
	if [ -z "$$PLIST" ]; then \
		echo "  ✗ boot path UNRESOLVABLE — no sh.brew.colima/homebrew.mxcl.colima plist on disk"; \
	elif [ "$$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$$PLIST" 2>/dev/null)" = "$(DOTFILES_DIR)/colima/colima-start.sh" ] \
	  && [ "$$(/usr/libexec/PlistBuddy -c 'Print :KeepAlive' "$$PLIST" 2>/dev/null)" = "true" ]; then \
		echo "  ✓ boot path supervised on disk (bare KeepAlive + bounded-retry wrapper) — $${PLIST##*/}"; \
	else \
		echo "  ✗ boot path NOT supervised — brew regenerated $${PLIST##*/}; run: make colima-restart"; \
	fi; \
	TARGET=$$($(BREW_SERVICE) target colima 2>/dev/null); \
	LOADED=$$(launchctl print "$$TARGET" 2>/dev/null | awk -F' = ' '/^[[:space:]]*program = /{ print $$2; exit }'); \
	if [ -z "$$LOADED" ]; then \
		echo "  ✗ launchd has no colima job loaded ($$TARGET)"; \
	elif [ "$$LOADED" = "$(DOTFILES_DIR)/colima/colima-start.sh" ]; then \
		echo "  ✓ launchd runs the wrapper (loaded job matches the file)"; \
	else \
		echo "  ✗ launchd runs the STOCK definition ($$LOADED) — file repaired, job stale; run: make colima-restart"; \
	fi
	@FAILS="$(HOME)/.local/state/colima-supervisor/consecutive-failures"; \
	[ -f "$$FAILS" ] && [ "$$(cat "$$FAILS")" != "0" ] \
		&& echo "  ! $$(cat "$$FAILS") consecutive start failures recorded — see /opt/homebrew/var/log/colima.log" \
		|| true

# Migrate off OrbStack → Colima. Guarded: refuses unless Colima is already running (so
# Docker never goes down), and aborts if OrbStack still holds containers (override with
# FORCE=1 once they're migrated or discarded). Also clears OrbStack's stale root-owned
# /usr/local/bin/docker symlink, which otherwise shadows brew's docker. Needs sudo for that.
.PHONY: orbstack-remove
orbstack-remove:
	@if ! brew list --cask orbstack >/dev/null 2>&1; then \
		echo "  · OrbStack not installed — nothing to do"; exit 0; \
	fi; \
	if ! colima status >/dev/null 2>&1; then \
		echo "  ✗ Colima not running — run 'make colima-start' first so Docker stays up"; exit 1; \
	fi; \
	if [ "$(FORCE)" != "1" ]; then \
		n=$$(docker --context orbstack ps -aq 2>/dev/null | grep -c . || true); \
		if [ -n "$$n" ] && [ "$$n" != "0" ]; then \
			echo "  ✗ OrbStack still has $$n container(s) — migrate them, then re-run with FORCE=1"; exit 1; \
		fi; \
	fi; \
	osascript -e 'quit app "OrbStack"' 2>/dev/null || true; \
	brew uninstall --cask orbstack --zap && echo "  ✓ OrbStack uninstalled + zapped"; \
	if [ -L /usr/local/bin/docker ] && ! readlink /usr/local/bin/docker | grep -q Cellar; then \
		sudo rm -f /usr/local/bin/docker \
			&& echo "  ✓ removed stale /usr/local/bin/docker symlink" \
			|| echo "  ! couldn't remove /usr/local/bin/docker (sudo) — rm it manually"; \
	fi; \
	echo "  Done. Verify: docker context show (-> colima) && docker ps"

# ============================================================================
# Brew — Brewfile manifest (the git history of Brewfile is the supply-chain
# audit trail; see the Brewfile header). Brewfile is brew-native only
# (taps + formulae + casks); npm/uv tools stay Makefile-managed.
# ============================================================================

.PHONY: brew-check
brew-check:
	@echo "  Checking machine against Brewfile..."
	@# --no-upgrade: membership, not freshness. Self-updating casks (tinycast)
	@# move ahead of brew's Caskroom record; outdated-ness is brew-upgrade's report.
	@brew bundle check --verbose --no-upgrade --file=$(DOTFILES_DIR)/Brewfile

.PHONY: brew-diff
brew-diff:
	@echo "  Installed but NOT declared in Brewfile (dry-run — review, then add or remove):"
	@brew bundle cleanup --file=$(DOTFILES_DIR)/Brewfile

.PHONY: brew-upgrade brew-upgrade-dry brew-upgrade-container update-inventory
# Guarded `brew upgrade` — see scripts/brew-upgrade.sh for the full rationale.
# Blanket-upgrading homebrew/core formulae is NOT the npm-style supply-chain
# risk (reviewed PRs, Homebrew-CI-built bottles) — the real hazard here is
# SILENT CONFIG REVERT on `caddy`: `brew upgrade caddy` drops the xcaddy-built
# dns.providers.cloudflare module (wildcard cert renewal fails ~60 days later,
# fix: make caddy-dns-build). `brew pin` is the actual enforcement — it makes
# a bare, hand-typed `brew upgrade` skip it too, not just this target — this
# script converges the pin and asserts the invariant afterward. Third-party
# taps and casks are reported, never auto-upgraded — that's /upgrade-deps' job.
brew-upgrade:
	@bash $(DOTFILES_DIR)/scripts/brew-upgrade.sh
brew-upgrade-dry:
	@bash $(DOTFILES_DIR)/scripts/brew-upgrade.sh --dry-run
# Deliberate only: stops every container service, and someone must be at the mini's screen afterwards.
brew-upgrade-container:
	@bash $(DOTFILES_DIR)/scripts/brew-upgrade.sh --container
# Read-only: what is pending on this Mac, and the mini too when run from the MacBook (skills/upgrade-deps/machine.md step 0).
update-inventory:
	@bash $(DOTFILES_DIR)/scripts/update-inventory.sh

# ============================================================================
# Clean — purge caches (brew, npm, pnpm, bun)
# ============================================================================

.PHONY: clean
clean:
	@echo ""
	@echo "  Cleaning caches..."
	@brew cleanup && echo "    ✓ brew cache"
	@find $(HOME)/.npm -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null; echo "    ✓ npm cache ($$(du -sh $(HOME)/.npm 2>/dev/null | cut -f1 || echo 0) freed)"
	@rm -rf $(HOME)/Library/pnpm/store && echo "    ✓ pnpm store"
	@rm -rf $(HOME)/.bun/install/cache && echo "    ✓ bun cache"
	@echo ""

LAUNCHAGENTS  := $(HOME)/Library/LaunchAgents
JOBRUN_STATE_DIR := $(HOME)/.local/state/jobs
# Exit 0 = the label is off on purpose (disabled or retired): a recipe that loads by itself skips it.
LAUNCHD_OFF = LAUNCHAGENTS="$(LAUNCHAGENTS)" JOBRUN_STATE_DIR="$(JOBRUN_STATE_DIR)" bash $(DOTFILES_DIR)/scripts/render-plists.sh --off
# Source dir for _render-plists; every surviving caller overrides this.
PLIST_DIR     ?= $(DOTFILES_DIR)/scripts

# Internal: render any plist list from $(PLIST_DIR) templates.
.PHONY: _render-plists
_render-plists:
	@LAUNCHAGENTS="$(LAUNCHAGENTS)" JOBRUN_STATE_DIR="$(JOBRUN_STATE_DIR)" PLIST_DIR="$(PLIST_DIR)" DOTFILES_DIR="$(DOTFILES_DIR)" \
		bash $(DOTFILES_DIR)/scripts/render-plists.sh $(PLISTS)

.PHONY: render-plists-test
CHECK_SERIAL += render-plists-test
render-plists-test: ## Hermetic suite for scripts/render-plists.sh (launchctl and plutil stubbed)
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/render-plists.sh $(DOTFILES_DIR)/scripts/render-plists.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/render-plists.test.sh

# ============================================================================
# usage-tracker — local SQLite token/cost telemetry across all AI tools
# ============================================================================
# Separate repo (~/SourceRoot/usage-tracker). It owns its own LaunchAgent
# template + installer; here we just install deps and hand off to its installer,
# so the plist (absolute bun + repo paths) stays the repo's concern. Skips
# cleanly if the repo isn't cloned, mirroring _setup-opencode.

.PHONY: _setup-usage-tracker
_setup-usage-tracker:
	@echo "  usage-tracker (token/cost telemetry, 15-min ingest)..."
	@if [ -f "$(SOURCEROOT)/usage-tracker/package.json" ]; then \
		( cd "$(SOURCEROOT)/usage-tracker" \
			&& bun install >/dev/null 2>&1 \
			&& bash launchd/install-agent.sh >/dev/null ) \
			&& echo "    ✓ deps installed + LaunchAgent loaded (com.jkrumm.usage-tracker)" \
			|| echo "    ✗ usage-tracker setup failed — run 'make install-agent' in the repo"; \
	else \
		echo "    · usage-tracker not cloned at $(SOURCEROOT)/usage-tracker — skipping"; \
	fi

# ============================================================================
# Secrets — headless SOPS+age cache (see ~/SourceRoot/dotfiles-private)
# ============================================================================
# Tooling lives here (public); the ref-list (headless.refs) + the encrypted
# cache live in the private repo. secrets-run is a drop-in `op` shim whose
# backend is selected per machine by ~/.config/secrets/backend:
#   op    (MacBook, human present)  — passthrough to live `op` (biometric)
#   cache (mini, headless)          — sops+age decrypt in memory, no prompts
# `secrets-run` (symlinked by `make setup`) is the runtime entrypoint for both.

.PHONY: secrets-seed
secrets-seed:
	@chmod +x $(DOTFILES_DIR)/scripts/secrets-seed.sh
	@SECRETS_PRIVATE_REPO="$(SECRETS_PRIVATE_REPO)" $(DOTFILES_DIR)/scripts/secrets-seed.sh

# Incremental: read ONLY the refs the sealed cache lacks (one new ref = one `op` read) and keep
# every other value. An unreachable 1Password account keeps its old values and is named once
# (exit 3); a dead new ref is named and skipped, the rest still seals (exit 3). This is what a "reseal" request for a new ref runs.
.PHONY: secrets-seed-new
secrets-seed-new:
	@chmod +x $(DOTFILES_DIR)/scripts/secrets-seed.sh
	@SECRETS_PRIVATE_REPO="$(SECRETS_PRIVATE_REPO)" $(DOTFILES_DIR)/scripts/secrets-seed.sh --new-only

# Mini side: raise the ONE reseal request for the refs the cache lacks (nothing when none are
# missing; once per missing-ref set). `status` lists them, `needed` is the Errand's own check.
.PHONY: secrets-reseal-request secrets-reseal-status
secrets-reseal-request:
	@bash $(DOTFILES_DIR)/scripts/secrets-reseal-request.sh request
secrets-reseal-status:
	@bash $(DOTFILES_DIR)/scripts/secrets-reseal-request.sh status

# The mini's own 1Password service account (per vault: dotfiles-private/service-account.grants), from the
# MacBook with the owner present; again after the list gains a vault (access is immutable).
.PHONY: secrets-service-account
secrets-service-account:
	@SECRETS_PRIVATE_REPO="$(SECRETS_PRIVATE_REPO)" bash $(DOTFILES_DIR)/scripts/op-service-account.sh create

.PHONY: op-service-account-test
op-service-account-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/op-service-account.sh $(DOTFILES_DIR)/scripts/op-service-account.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/op-service-account.test.sh

# Rotate the mini age key + re-seal the cache under a fresh recipient (use if the
# private key may be exposed). Never prints the key; reseeds atomically. MINI-only.
.PHONY: secrets-rotate
secrets-rotate:
	@chmod +x $(DOTFILES_DIR)/scripts/secrets-rotate.sh
	@SECRETS_PRIVATE_REPO="$(SECRETS_PRIVATE_REPO)" DOTFILES_DIR="$(DOTFILES_DIR)" $(DOTFILES_DIR)/scripts/secrets-rotate.sh

# Tailscale serve/funnel bindings — declared in dotfiles-private per machine
# (tailscale-serve.<machine>.conf), applied here. Serve config pins the machine's
# MagicDNS name, so a device rename orphans every binding; re-applying is the fix.
.PHONY: tailscale-serve tailscale-serve-check tailscale-status tailscale-upgrade herdr-core-clean-restart
tailscale-status: ## Read-only: every machine's Tailscale daemon against the latest stable (from the MacBook)
	@bash scripts/tailscale-upgrade.sh status
tailscale-upgrade: ## Upgrade Tailscale one node at a time from the MacBook, proving each daemon came back: HOST=homelab|vps|mini, default all three (docs/tailnet.md §Updates)
	@for h in $(or $(HOST),homelab vps mini); do bash scripts/tailscale-upgrade.sh $$h || exit 1; done
tailscale-serve:
	@chmod +x $(DOTFILES_DIR)/scripts/tailscale-serve.sh
	@SECRETS_PRIVATE_REPO="$(SECRETS_PRIVATE_REPO)" $(DOTFILES_DIR)/scripts/tailscale-serve.sh

tailscale-serve-check:
	@chmod +x $(DOTFILES_DIR)/scripts/tailscale-serve.sh
	@SECRETS_PRIVATE_REPO="$(SECRETS_PRIVATE_REPO)" $(DOTFILES_DIR)/scripts/tailscale-serve.sh --check

# Tailnet-wide ACL as code — declared in dotfiles-private/tailscale-acl.jsonc,
# applied here. Moved out of homelab-private 2026-07-27: the ACL governs Mac↔Mac
# ssh, rb, phone and e-reader, none of which is homelab's, and
# living there put it on the one machine that CANNOT apply it (the API key is
# op://Private, refused by the mini's cache by design).
#
# ALWAYS `tailscale-acl-diff` before `-push`: push overwrites the whole tailnet
# ACL, and a bad rule can lock you out of every host at once. Push prompts for
# confirmation; ACL_PUSH_YES=1 bypasses it for non-interactive use.
.PHONY: tailscale-acl-pull tailscale-acl-diff tailscale-acl-push
tailscale-acl-pull:
	@chmod +x $(DOTFILES_DIR)/scripts/tailscale-acl-sync.sh
	@SECRETS_PRIVATE_REPO="$(SECRETS_PRIVATE_REPO)" $(DOTFILES_DIR)/scripts/tailscale-acl-sync.sh pull

tailscale-acl-diff:
	@chmod +x $(DOTFILES_DIR)/scripts/tailscale-acl-sync.sh
	@SECRETS_PRIVATE_REPO="$(SECRETS_PRIVATE_REPO)" $(DOTFILES_DIR)/scripts/tailscale-acl-sync.sh diff

tailscale-acl-push:
	@chmod +x $(DOTFILES_DIR)/scripts/tailscale-acl-sync.sh
	@SECRETS_PRIVATE_REPO="$(SECRETS_PRIVATE_REPO)" $(DOTFILES_DIR)/scripts/tailscale-acl-sync.sh push

# Lint the shim + its harness. Static-only, runs on ANY machine (no cache/age key needed).
.PHONY: secrets-lint
secrets-lint:
	@command -v shellcheck >/dev/null 2>&1 || { echo "  ✗ shellcheck not installed — run 'brew bundle' (it's in the Brewfile)"; exit 1; }
	@shellcheck $(DOTFILES_DIR)/scripts/secrets-run $(DOTFILES_DIR)/scripts/secrets-run-diagnostics.sh \
		$(DOTFILES_DIR)/scripts/secrets-run.test.sh \
		$(DOTFILES_DIR)/scripts/secrets-seed.sh $(DOTFILES_DIR)/scripts/secrets-seed.test.sh \
		$(DOTFILES_DIR)/scripts/secrets-seed-batch.test.sh $(DOTFILES_DIR)/scripts/secrets-seed-retry.test.sh
	@echo "  ✓ shellcheck clean (secrets-run + diagnostics + secrets-seed + harnesses)"
	@# The batch-resolve harness is hermetic (stubbed op, no account, no age key, no
	@# cache backend), so unlike secrets-seed.test.sh it can run HERE — on the machine
	@# where a human actually runs `make secrets-seed`. It guards how many 1Password
	@# dialogs a reseal costs, which is exactly the thing that regressed.
	@chmod +x $(DOTFILES_DIR)/scripts/secrets-seed-batch.test.sh
	@$(DOTFILES_DIR)/scripts/secrets-seed-batch.test.sh
	@# Same for the per-ref breaker + ref-vs-access classifier suite (stubbed op, no
	@# account): it guards that an access failure aborts instead of fanning out dialogs.
	@chmod +x $(DOTFILES_DIR)/scripts/secrets-seed-retry.test.sh
	@$(DOTFILES_DIR)/scripts/secrets-seed-retry.test.sh

# Functional regression suite for the shim + the seed. MINI-ONLY: both harnesses'
# preflight requires the `cache` backend (+ secrets-run.test.sh needs an age key).
# Lints first. Run after any change to secrets-run or secrets-seed.sh.
.PHONY: secrets-test
secrets-test: secrets-lint
	@chmod +x $(DOTFILES_DIR)/scripts/secrets-run.test.sh
	@$(DOTFILES_DIR)/scripts/secrets-run.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/secrets-seed.test.sh
	@$(DOTFILES_DIR)/scripts/secrets-seed.test.sh

# Seed harness (stubbed op, throwaway age key + repo): incremental seal, per-account
# degradation, dead refs, the ssh read-back. Hermetic — it brings its own backend marker.
.PHONY: secrets-seed-test secrets-reseal-request-test
secrets-seed-test:
	@chmod +x $(DOTFILES_DIR)/scripts/secrets-seed.test.sh
	@$(DOTFILES_DIR)/scripts/secrets-seed.test.sh

# The requester's harness (stubbed ask-human, JSON cache): one request per missing-ref set.
secrets-reseal-request-test:
	@shellcheck $(DOTFILES_DIR)/scripts/secrets-reseal-request.sh $(DOTFILES_DIR)/scripts/secrets-reseal-request.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/secrets-reseal-request.test.sh
	@$(DOTFILES_DIR)/scripts/secrets-reseal-request.test.sh

# Guard regression suite for the hourly secrets-cache reseed. Fully hermetic —
# stubs ssh/op/pgrep/ioreg and drives a local bare repo as `origin`, so it runs
# on either machine and touches no network. It existed for weeks wired into no
# target at all; an unrun test is a comment.
.PHONY: opbackup-seed-test
opbackup-seed-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/opbackup-seed-auto.sh $(DOTFILES_DIR)/scripts/opbackup-seed-auto.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/opbackup-seed-auto.test.sh
	@$(DOTFILES_DIR)/scripts/opbackup-seed-auto.test.sh

# The wake hook under launchd's default PATH: its `env bun` report programs must start.
CHECK_SERIAL += wakeup-test
.PHONY: wakeup-test
wakeup-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/wakeup.sh $(DOTFILES_DIR)/scripts/wakeup.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/wakeup.test.sh

# brain-sync.sh's report of edits left in the stash. Hermetic: two scratch clones of a local bare origin.
CHECK_SERIAL += brain-sync-test
CHECK_SERIAL += claude-pretrust-test
.PHONY: brain-sync-test
brain-sync-test:
	@shellcheck -S warning $(DOTFILES_DIR)/brain/brain-sync.sh $(DOTFILES_DIR)/brain/brain-sync.test.sh
	@$(DOTFILES_DIR)/brain/brain-sync.test.sh

# brain-backup.sh's heartbeat and lock wait. Hermetic: a scratch vault over a local bare repo as origin and a push
# URL that refuses connections, so nothing leaves the machine.
.PHONY: brain-backup-test
brain-backup-test:
	@shellcheck -S warning $(DOTFILES_DIR)/brain/brain-backup.sh $(DOTFILES_DIR)/brain/brain-backup.test.sh
	@$(DOTFILES_DIR)/brain/brain-backup.test.sh

# Resolver regression suite. scripts/lib/brew-service.sh decides WHICH plist the
# supervise/status/restart targets read and rewrite, so a bug here disarms a boot
# path silently — the exact failure the resolver exists to end. Hermetic: it
# drives the lib over a scratch dir and never touches a live LaunchAgent.
# Hermetic suites for the rd work / rd say host script (agent-name collisions, say delivery verification, FACTORY_SESSION at spawn, which path rd takes when the factory answers, holds, fails or is absent) and the factory hooks in settings.template.json.
.PHONY: rd-test
rd-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/remote-dev-say.test.sh $(DOTFILES_DIR)/scripts/remote-dev-factory-env.test.sh $(DOTFILES_DIR)/scripts/remote-dev-factory.test.sh $(DOTFILES_DIR)/scripts/remote-dev-fake-hc.sh $(DOTFILES_DIR)/scripts/factory-hooks.test.sh $(DOTFILES_DIR)/scripts/remote-dev-help.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/remote-dev-say.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/remote-dev-help.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/remote-dev-factory-env.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/remote-dev-factory.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/factory-hooks.test.sh

# Hermetic suites for the `claude` function's account marker (stubbed claude / claude-account / hc), the folder-trust sync, the verify suite's login/<id> grading, the heartbeat's login-expiry grading, the claude-relogin scripts and the accounts push.
.PHONY: claude-launcher-test
claude-launcher-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/claude-launcher.test.sh $(DOTFILES_DIR)/scripts/claude-pretrust.sh $(DOTFILES_DIR)/scripts/claude-trust-sync.sh $(DOTFILES_DIR)/scripts/claude-trust-sync.test.sh $(DOTFILES_DIR)/scripts/claude-accounts-verify.test.sh $(DOTFILES_DIR)/scripts/claude-relogin.sh $(DOTFILES_DIR)/scripts/claude-login-browser.sh $(DOTFILES_DIR)/scripts/lib/claude-login.sh $(DOTFILES_DIR)/scripts/lib/claude-auth-check.sh $(DOTFILES_DIR)/scripts/claude-relogin.test.sh $(DOTFILES_DIR)/scripts/devhost-login-expiry.test.sh $(DOTFILES_DIR)/scripts/statusline.sh $(DOTFILES_DIR)/scripts/statusline.test.sh $(DOTFILES_DIR)/scripts/claude-account-push.sh $(DOTFILES_DIR)/scripts/claude-account-push.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/claude-launcher.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/claude-account-push.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/claude-trust-sync.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/claude-accounts-verify.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/claude-relogin.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/devhost-login-expiry.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/statusline.test.sh

# Hermetic: a run SIGKILLed mid-write leaves its progress file; the next run folds it into the log and removes the temporary copy.
.PHONY: claude-pretrust-test
claude-pretrust-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/claude-pretrust.sh $(DOTFILES_DIR)/scripts/claude-pretrust.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/claude-pretrust.test.sh

.PHONY: brew-service-test
brew-service-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/lib/brew-service.sh $(DOTFILES_DIR)/scripts/brew-service.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/brew-service.test.sh
	@$(DOTFILES_DIR)/scripts/brew-service.test.sh

# check_launchd_restarts regression suite: which launchd restarts page and which
# are report-only (deliberate-restart markers, SIGTERM, kills, exit codes) and
# the marker lifecycle. Hermetic — a stubbed launchctl over a scratch state dir,
# never a live job or the real heartbeat state. Runs on either machine.
# caddy-registry.py: the port rows, the path column and every refusal (hermetic; needs the caddy binary).
.PHONY: caddy-registry-test
caddy-registry-test:
	@python3 -I $(DOTFILES_DIR)/scripts/lib/caddy-registry.test.py

# backup-1password.py: the remote-size check and the item-count drop guard that gate the prune (hermetic).
.PHONY: backup-1password-test
backup-1password-test:
	@python3 -I $(DOTFILES_DIR)/scripts/backup-1password.test.py

# tailscale-serve.sh: CLI resolution via lib/tailscale-cli.sh, --check vs apply, sudo+socket on mutating calls (hermetic; stub CLI).
.PHONY: tailscale-serve-test
tailscale-serve-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/tailscale-serve.sh $(DOTFILES_DIR)/scripts/tailscale-serve.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/tailscale-serve.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/tailscale-serve.test.sh

# caddy-tailnet.sh extra FQDN doors: block shape, validation refusals, missing file (hermetic; scratch overrides only).
.PHONY: caddy-tailnet-test
caddy-tailnet-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/caddy-tailnet.sh $(DOTFILES_DIR)/scripts/caddy-tailnet.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/caddy-tailnet.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/caddy-tailnet.test.sh

.PHONY: agent-refresh-test
agent-refresh-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/agent-refresh.sh $(DOTFILES_DIR)/scripts/agent-refresh.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/agent-refresh.test.sh

.PHONY: launchd-restarts-test
launchd-restarts-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/lib/launchd-restarts.sh $(DOTFILES_DIR)/scripts/launchd-restarts.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/launchd-restarts.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/launchd-restarts.test.sh

# check_swapouts regression suite: the swapout-rate delta that pages on a memory
# storm, and the reset/seed guard that must NOT page across a reboot. Hermetic —
# a stubbed sysctl and a scratch state dir, never the real heartbeat state. Runs
# on either machine.
.PHONY: swapout-rate-test
swapout-rate-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/lib/swapout-rate.sh $(DOTFILES_DIR)/scripts/swapout-rate.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/swapout-rate.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/swapout-rate.test.sh

# Heartbeat bounded-run suite: a hung tool fails only its own component, the composite budget,
# side monitors push first and independently, exit 0 unless a push failed. Hermetic: stub curl
# on PATH, DEVHOST_COMPONENTS narrows the composite. Runs on either machine.
.PHONY: devhost-heartbeat-test
devhost-heartbeat-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/devhost-health-check.sh $(DOTFILES_DIR)/scripts/lib/devhost-forensics.sh $(DOTFILES_DIR)/scripts/lib/factory-watchdog.sh $(DOTFILES_DIR)/scripts/devhost-heartbeat.test.sh $(DOTFILES_DIR)/scripts/recovery-check.sh $(DOTFILES_DIR)/scripts/recovery-check.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/devhost-heartbeat.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/recovery-check.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/devhost-heartbeat.test.sh

# After a boot: how many kept Claude terminals are resumable, running claude, waiting, skipped (read-only; no core, no
# measurement). `make recovery-check ARGS=--json` for the per-terminal rows. docs/devhost-health.md §Recovery after a boot.
.PHONY: recovery-check
recovery-check: ## Read-only: resumable vs running-claude terminals, with hc-resume's last verdict per terminal (ARGS=--json)
	@/bin/bash $(DOTFILES_DIR)/scripts/recovery-check.sh $(ARGS)

# Hermetic suites for the scripts whose logic guards real invariants: the brew upgrade invariants, the drift
# classification, the ruleset tiers, the secrets-rotate rollback ordering and the opbackup run/skip gating.
# Stubbed tools on PATH and sandbox copies; never real brew, launchd, op, Keychain, GitHub or network.
.PHONY: brew-upgrade-test bun-bin-test bun-move-test bun-upgrade bun-cleanup drift-check-test github-config-test secrets-rotate-test opbackup-auto-test
brew-upgrade-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/brew-upgrade.sh $(DOTFILES_DIR)/scripts/brew-upgrade.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/brew-upgrade.test.sh

bun-bin-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/lib/bun-bin.sh $(DOTFILES_DIR)/scripts/bun-bin.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/bun-bin.test.sh

bun-move-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/bun-move.sh $(DOTFILES_DIR)/scripts/bun-move.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/bun-move.test.sh

# The system Bun (oven-sh/bun tap) moves in two steps, never one: `bun-upgrade` keeps the old Cellar path under the
# services still running on it, `bun-cleanup` refuses until none does. skills/upgrade-deps/machine.md §Bun has the order.
bun-upgrade: ## Upgrade the oven-sh/bun formula only, install cleanup off, no restart; lists the bun processes still on the old path
	@/bin/bash $(DOTFILES_DIR)/scripts/bun-move.sh upgrade

bun-cleanup: ## After the proofs: remove ~/.bun/bin/bun and the old Cellar path; refuses while a process or plist still uses an old Bun
	@/bin/bash $(DOTFILES_DIR)/scripts/bun-move.sh cleanup

drift-check-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/drift-check.sh $(DOTFILES_DIR)/scripts/drift-check.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/drift-check.test.sh

github-config-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/github-config.sh $(DOTFILES_DIR)/scripts/github-config.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/github-config.test.sh

secrets-rotate-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/secrets-rotate.sh $(DOTFILES_DIR)/scripts/secrets-rotate.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/secrets-rotate.test.sh

opbackup-auto-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/opbackup-auto.sh $(DOTFILES_DIR)/scripts/opbackup-auto.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/opbackup-auto.test.sh

# deploy-guard suite: a linked worktree is refused by `make deploy`, the main checkout passes. Hermetic.
.PHONY: deploy-guard-test
deploy-guard-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/deploy-guard.sh $(DOTFILES_DIR)/scripts/deploy-guard.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/deploy-guard.test.sh
	@$(DOTFILES_DIR)/scripts/deploy-guard.test.sh

# human-queue regression suite: gui-run's dialog outcomes (Run/Deny/timeout/
# osascript failure), the AppleScript-injection and control-byte safety
# properties, the over-long-command refusal, the dev-host guard, and the
# shared validate_id/push pre-ssh guard clauses. Hermetic — stubs osascript,
# never opens a real ssh connection or shows a real dialog. Runs on either
# machine.
.PHONY: human-queue-test
human-queue-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/human-queue.sh $(DOTFILES_DIR)/scripts/ask-human.sh $(DOTFILES_DIR)/scripts/lib/human-queue-json.sh $(DOTFILES_DIR)/scripts/human-queue.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/human-queue.test.sh
	@$(DOTFILES_DIR)/scripts/human-queue.test.sh

# paper: the scan, inbox, document-index and print CLI on PATH (rules/clis.md, skill documents). The code is apps/paper in argo. On the MacBook
# scripts/paper-link.sh clones or fast-forwards ~/SourceRoot/argo, runs apps/paper's `make install` and sets the host to the mini; on the mini
# Argo's deploy links it. Both retire the old print link. Setup and dotfiles-sync (config/macbook-sync.tsv) both run this target, so it needs no
# 1Password, sudo or SSH identity.
.PHONY: paper-link
paper-link: ## Put paper on PATH (MacBook: argo checkout, link, host config; mini: left to Argo's deploy)
	@mkdir -p "$(HOME)/.local/bin"
	@chmod +x $(DOTFILES_DIR)/scripts/paper-link.sh
	@$(DOTFILES_DIR)/scripts/paper-link.sh

.PHONY: paper-link-test
paper-link-test: ## paper-link (clone or fast-forward, install, mini no-op, MacBook host config, old print link retired), hermetic
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/paper-link.sh $(DOTFILES_DIR)/scripts/paper-link.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/paper-link.test.sh
	@$(DOTFILES_DIR)/scripts/paper-link.test.sh

.PHONY: agent-note-test
agent-note-test: ## agent-note (mini <-> MacBook notes) and the MacBook ask-human entry point, hermetic
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/agent-note.sh $(DOTFILES_DIR)/scripts/agent-note.test.sh $(DOTFILES_DIR)/scripts/ask-human-local.sh $(DOTFILES_DIR)/scripts/ask-human-local.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/agent-note.test.sh $(DOTFILES_DIR)/scripts/ask-human-local.test.sh
	@$(DOTFILES_DIR)/scripts/agent-note.test.sh
	@$(DOTFILES_DIR)/scripts/ask-human-local.test.sh

.PHONY: rollhook-install
rollhook-install: ## Install the pinned rollhook CLI release under ~/.local/libexec/rollhook (setup runs it)
	@bash $(DOTFILES_DIR)/scripts/rollhook-install.sh

.PHONY: rollhook-test
rollhook-test: ## The rollhook launcher (token per verb, no secret for help) and the pinned installer, hermetic
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/rollhook.sh $(DOTFILES_DIR)/scripts/rollhook-install.sh $(DOTFILES_DIR)/scripts/rollhook.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/rollhook.test.sh
	@$(DOTFILES_DIR)/scripts/rollhook.test.sh

.PHONY: oc-lead-test
oc-lead-test: ## oc-lead (a factory lead on OpenCode): argv, gateway env, config content, hermetic
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/oc-lead $(DOTFILES_DIR)/scripts/oc-lead.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/oc-lead.test.sh
	@$(DOTFILES_DIR)/scripts/oc-lead.test.sh
CHECK_SERIAL += oc-lead-test

.PHONY: iumac-gate-test macbook-sync-test authorized-keys-sync-test
iumac-gate-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/iumac-gate.sh $(DOTFILES_DIR)/scripts/claude-account-snapshot.sh $(DOTFILES_DIR)/scripts/iumac-gate.test.sh $(DOTFILES_DIR)/scripts/macbook-file.sh
	@chmod +x $(DOTFILES_DIR)/scripts/iumac-gate.test.sh
	@$(DOTFILES_DIR)/scripts/iumac-gate.test.sh
macbook-sync-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/macbook-sync.sh $(DOTFILES_DIR)/scripts/macbook-sync.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/macbook-sync.test.sh
	@$(DOTFILES_DIR)/scripts/macbook-sync.test.sh

authorized-keys-sync-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/authorized-keys-sync.sh $(DOTFILES_DIR)/scripts/authorized-keys-sync.test.sh
	@chmod +x $(DOTFILES_DIR)/scripts/authorized-keys-sync.test.sh
	@$(DOTFILES_DIR)/scripts/authorized-keys-sync.test.sh

# Hook regression suite. Hooks are symlinked live into ~/.claude/hooks, so a bug
# here gates real tool calls immediately — run after any hook edit.
.PHONY: hooks-test
hooks-test:
	@# 30 s, not bun's 5: these spawn git and the hooks, 13 s per test on a loaded runner.
	@bun test --timeout=30000 $(DOTFILES_DIR)/hooks/
	@# The guards' process tests again, spawning the dispatcher instead of each guard's own entry.
	@GUARD_ENTRY=bash-guard.ts bun test --timeout=30000 $(addprefix $(DOTFILES_DIR)/hooks/,$(addsuffix .test.ts,protect-branches broad-kill-guard review-bypass-guard herdr-core-guard launchd-env-guard test-slot))

CHECK_SERIAL += opencode-plugins-test
.PHONY: opencode-plugins-test opencode-guard-probe
opencode-plugins-test: ## bun test for the OpenCode plugins (claude-hooks.js, claude-guards.js)
	@bun test $(DOTFILES_DIR)/config/opencode/plugins/

opencode-guard-probe: ## the installed OpenCode build must deny a known command through claude-guards (ARGS="--bin <build>")
	@bun $(DOTFILES_DIR)/scripts/opencode-guard-probe.ts $(ARGS)

.PHONY: secrets-backend-cache
secrets-backend-cache:
	@mkdir -p "$(HOME)/.config/secrets"
	@echo "cache" > "$(HOME)/.config/secrets/backend"
	@echo "  ✓ backend marker set to 'cache' (this machine now decrypts headlessly)"
	@if [ -f "$(HOME)/.config/sops/age/keys.txt" ]; then \
		echo "  ✓ age key present ($(HOME)/.config/sops/age/keys.txt)"; \
	else \
		echo "  ✗ age key missing — generate one: age-keygen -o $(HOME)/.config/sops/age/keys.txt"; \
		echo "    then add its public key as a recipient in $(SECRETS_PRIVATE_REPO)/.sops.yaml and reseed"; \
	fi

# One-shot staleness push for the SOPS+age secrets cache (green while fresh,
# red once past the max age). The weekly LaunchAgent that used to run this is
# gone — the 300 s devhost-health agent pushes the same monitor — but the
# opbackup reseed guard still runs this after a reseal, and it is the on-demand
# check. See scripts/secrets-freshness-check.sh.
.PHONY: secrets-freshness-check
secrets-freshness-check:
	@bash $(DOTFILES_DIR)/scripts/secrets-freshness-check.sh

# Guarded auto-trigger for the 1Password vault backup (`opbackup`). Present-human
# machines only — the backup is biometric end to end and there is deliberately no
# unattended path, so this removes the REMEMBERING, not the human. Hourly fire,
# with every real decision in scripts/opbackup-auto.sh. Opt-in per machine like
# remote-access, not part of the default setup chain.
.PHONY: opbackup-setup opbackup-teardown opbackup-check
opbackup-setup: herdr-core-launcher
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "op" ]; then \
		echo "  ✗ secrets backend is '$${BACKEND:-unset}', not 'op' — this is not a present-human machine."; \
		echo "    The backup needs a biometric approval nobody is there to give. Refusing."; \
		exit 1; \
	fi
	@MISSING=""; \
	for bin in op age uv rsync; do \
		command -v $$bin >/dev/null 2>&1 || MISSING="$$MISSING $$bin"; \
	done; \
	if [ -n "$$MISSING" ]; then echo "  ✗ missing on PATH:$$MISSING"; exit 1; fi; \
	echo "  ✓ op, age, uv, rsync present"
	@chmod +x $(DOTFILES_DIR)/scripts/opbackup-auto.sh $(DOTFILES_DIR)/scripts/opbackup-seed-auto.sh
	@bash $(DOTFILES_DIR)/scripts/opbackup-auto.sh --seed-stamp
	@mkdir -p "$(LAUNCHAGENTS)"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.opbackup" PLIST_DIR="$(DOTFILES_DIR)/scripts"
	@echo "    ↳ hourly at :17 → runs opbackup once >5d stale, screen unlocked, homelab reachable"

opbackup-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.opbackup.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST"; \
	echo "  ✓ opbackup auto-trigger torn down (unloaded + plist removed; stamps kept)"

# Run the guard once, printing which precondition it stopped at. Add FORCE=1 to
# bypass the freshness/backoff/lock checks and actually back up now.
opbackup-check:
	@bash $(DOTFILES_DIR)/scripts/opbackup-auto.sh $(if $(FORCE),--force,)

# Every-15-min copytruncate rotation for the LaunchAgent logs this repo owns. Needed
# because moving those logs out of /tmp removed the only thing that had ever
# bounded them — macOS's periodic cleanup, which DELETES rather than truncates
# and left every KeepAlive agent writing into an unlinked inode.
# /tmp/walkingpad.err was 35 MB with nothing rotating it. newsyslog.d is not an
# option: it needs root, and this machine's root password is deliberately
# MacBook-only. See scripts/log-rotate.sh for the copytruncate rationale.
.PHONY: log-rotate-setup log-rotate-teardown log-rotate-check log-rotate-test
log-rotate-setup:
	@mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.log-rotate" PLIST_DIR="$(DOTFILES_DIR)/scripts"
	@echo "    ↳ every 15 min → copytruncate any owned log past 16 MB, keep one .1 generation"
log-rotate-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.log-rotate.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.log-rotate.json"; \
	echo "  ✓ log-rotate torn down (unloaded, plist and jobrun state removed)"
log-rotate-check:
	@bash $(DOTFILES_DIR)/scripts/log-rotate.sh
# The daily doctor (docs/ops-signals.md, scripts/doctor-signals.ts): one factory signal per FAIL. Dev host only: the filing
# path is the mini's. `doctor-signals-run` runs it once now and files signals. Teardown removes the jobrun state file too.
.PHONY: doctor-signals-setup doctor-signals-teardown doctor-signals-run doctor-signals-test
doctor-signals-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — doctor-signals skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/doctor-signals.ts"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.doctor" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ daily at 06:45 → make doctor, one factory signal per FAIL on its owner repo; log: ~/Library/Logs/doctor.log"
doctor-signals-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.doctor.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.doctor.json"; \
	echo "  ✓ doctor-signals torn down (unloaded, plist and jobrun state removed)"
doctor-signals-run:
	@bun $(DOTFILES_DIR)/scripts/doctor-signals.ts
doctor-signals-test:
	@bun test $(DOTFILES_DIR)/scripts/doctor-signals.test.ts

doctor-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/doctor.sh $(DOTFILES_DIR)/scripts/doctor.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/doctor.test.sh

log-rotate-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/log-rotate.sh $(DOTFILES_DIR)/scripts/log-rotate.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/log-rotate.test.sh

# Daily sweep of what regrows on disk (Docker build cache, Colima fstrim, $TMPDIR,
# package caches, simulators). Both machines — every step self-skips when its tool is missing.
# Converged by `make setup`. Teardown removes the jobrun state file too, or jobs-grade would
# grade the retired label `unloaded` forever. `disk-sweep-run` runs every step once, docker
# included — the sanctioned route for those commands, since a hook blocks raw docker here.
.PHONY: disk-sweep-setup disk-sweep-teardown disk-sweep-run disk-sweep-test disk-sweep-fstrim-setup disk-sweep-fstrim-teardown
disk-sweep-setup:
	@mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.disk-sweep" PLIST_DIR="$(DOTFILES_DIR)/scripts"
	@echo "    ↳ daily at 04:40 → docker (5 GB cache cap, 48 h unused images, anonymous volumes), fstrim colima, stale tmp entries, stale git maintenance locks, Instruments traces, package caches, the Bun transpiler cache, Lima IPSWs, old simulator runtimes, closed Issues' worktree build dirs, deps of idle IuRoot worktrees, stale cargo seeds, closed and idle ~/cache scratch, 14-day wave clones, sccache over cap; log: ~/Library/Logs/disk-sweep.log"
disk-sweep-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.disk-sweep.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.disk-sweep.json"; \
	echo "  ✓ disk-sweep torn down (unloaded, plist and jobrun state removed)"
disk-sweep-run:
	@bash $(DOTFILES_DIR)/scripts/disk-sweep.sh
disk-sweep-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/disk-sweep.sh $(DOTFILES_DIR)/scripts/disk-sweep.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/disk-sweep.test.sh

# sccache, one native service (config/mini/services.yaml): the compiler-cache server every RUSTC_WRAPPER=sccache build on the mini
# reaches on 127.0.0.1:4226. Launchd owns it: Interactive priority (a rustc the server runs keeps the server's priority, not the
# build's), KeepAlive, a clean environment, a 15 GiB cap, never idle. Dev host only. A server a build started holds the port and is
# not launchd's: setup stops it and launchd starts the replacement (a client meanwhile compiles locally, rc 0).
SCCACHE_LABEL := com.jkrumm.sccache
.PHONY: sccache-setup sccache-teardown
sccache-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — sccache service skipped"; exit 0; fi; \
	command -v sccache >/dev/null 2>&1 || { echo "    ✗ sccache is not installed (brew install sccache)"; exit 1; }; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="$(SCCACHE_LABEL)" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	UID_=$$(id -u); \
	if $(LAUNCHD_OFF) "$(SCCACHE_LABEL)"; then exit 0; fi; \
	launchctl print "gui/$$UID_/$(SCCACHE_LABEL)" >/dev/null 2>&1 || launchctl bootstrap "gui/$$UID_" "$(LAUNCHAGENTS)/$(SCCACHE_LABEL).plist" || { echo "    ✗ $(SCCACHE_LABEL): bootstrap failed"; exit 1; }; \
	job=$$(launchctl print "gui/$$UID_/$(SCCACHE_LABEL)" 2>/dev/null | awk '$$1 == "pid" && $$2 == "=" {print $$3; exit}'); \
	holder=$$(lsof -nP -tiTCP:4226 -sTCP:LISTEN 2>/dev/null | head -1); \
	if [ -n "$$holder" ] && [ "$$holder" != "$$job" ]; then \
		case "$$(ps -o comm= -p "$$holder")" in \
		*sccache*) echo "    ↳ a sccache server a build started holds 127.0.0.1:4226 (pid $$holder): stopping it, launchd starts the replacement"; \
			sccache --stop-server >/dev/null 2>&1 || true; \
			for i in 1 2 3 4 5 6 7 8 9 10; do lsof -nP -tiTCP:4226 -sTCP:LISTEN >/dev/null 2>&1 || break; sleep 1; done; \
			launchctl kickstart -k "gui/$$UID_/$(SCCACHE_LABEL)" >/dev/null 2>&1 || true;; \
		*) echo "    ✗ 127.0.0.1:4226 is held by $$(ps -o comm= -p "$$holder"), not sccache: free the port first"; exit 1;; \
		esac; \
	fi; \
	echo "    ↳ $(SCCACHE_LABEL): Interactive, KeepAlive, 127.0.0.1:4226, 15 GiB cap, never idle; log ~/Library/Logs/sccache.log"
sccache-teardown:
	@PLIST="$(LAUNCHAGENTS)/$(SCCACHE_LABEL).plist"; \
	launchctl bootout "gui/$$(id -u)/$(SCCACHE_LABEL)" 2>/dev/null || launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST"; \
	echo "  ✓ sccache torn down (unloaded, plist removed; a server a build started keeps running until it stops)"

# Nightly packs of settled agent transcripts to the HomeLab disk (scripts/agent-history.ts, docs/storage.md §Agent
# history). Dev host only. The suite runs with the other `scripts/*.test.ts` in jobs-test.
.PHONY: agent-history-setup agent-history-teardown agent-history-run
agent-history-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — agent-history skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/agent-history.ts"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.agent-history" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ daily at 07:30 → settled transcripts, slimmed and redacted, into homelab hdd/inbox/agent-history; log: ~/Library/Logs/agent-history.log"
agent-history-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.agent-history.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.agent-history.json"; \
	echo "  ✓ agent-history torn down (unloaded, plist and jobrun state removed; ledger and packs stay)"
agent-history-run: ## Pack settled agent transcripts once now (the nightly job's own run, foreground)
	@nice -n 10 bun $(DOTFILES_DIR)/scripts/agent-history.ts

# The daily disk budget check (docs/disk.md, scripts/disk-budget.ts): config/mini/disk-budget.yaml measured on disk (docs/disk.md §The measure), one factory signal
# per row over its cap. Dev host only: the table describes the mini. `disk-budget-test` lints the committed table (caps under the
# commit limit, docs/disk.md in sync) and runs the suite; `disk-budget-run` measures once now and files signals.
.PHONY: disk-budget-setup disk-budget-teardown disk-budget-run disk-budget-test disk-budget-docs
disk-budget-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — disk-budget skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/disk-budget.ts"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.disk-budget" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ daily at 06:15 → measures config/mini/disk-budget.yaml, status file ~/.local/state/disk-budget/status.json, one signal per row over cap; log: ~/Library/Logs/disk-budget.log"
disk-budget-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.disk-budget.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.disk-budget.json"; \
	echo "  ✓ disk-budget torn down (unloaded, plist and jobrun state removed)"
disk-budget-run:
	@bun $(DOTFILES_DIR)/scripts/disk-budget.ts check
disk-budget-docs: ## Re-render the disk budget table into docs/disk.md after an edit of config/mini/disk-budget.yaml
	@bun $(DOTFILES_DIR)/scripts/disk-budget.ts table --write
disk-budget-test:
	@bun $(DOTFILES_DIR)/scripts/disk-budget.ts lint
	@bun test $(DOTFILES_DIR)/scripts/disk-budget.test.ts

# The weekly UI SDK watch (scripts/ui-sdk-watch.ts, plan row loop-sdk-watch): npm's latest tag of @ui-sdk/react and shadcn's
# default base, against basalt-ui's exact pin; one factory signal on basalt-ui per trigger. Dev host only.
.PHONY: ui-sdk-watch-setup ui-sdk-watch-teardown ui-sdk-watch-run ui-sdk-watch-test
ui-sdk-watch-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$$\{BACKEND:-unset}) — ui-sdk-watch skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/ui-sdk-watch.ts"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.ui-sdk-watch" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ Mondays at 06:30 → npm latest and shadcn's default base, one factory signal on basalt-ui per trigger; log: ~/Library/Logs/ui-sdk-watch.log"
ui-sdk-watch-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.ui-sdk-watch.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.ui-sdk-watch.json"; \
	echo "  ✓ ui-sdk-watch torn down (unloaded, plist and jobrun state removed)"
ui-sdk-watch-run:
	@bun $(DOTFILES_DIR)/scripts/ui-sdk-watch.ts check
ui-sdk-watch-test:
	@bun test $(DOTFILES_DIR)/scripts/ui-sdk-watch.test.ts

# The daily presence sync (scripts/presence-sync, plan row presence-job): `factory about list` into jkrumm.com (push, which
# deploys), the home page's figures and each shown repo's GitHub About. Dev host only.
.PHONY: presence-sync-setup presence-sync-teardown presence-sync-run presence-sync-test
presence-sync-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — presence-sync skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/presence-sync"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.presence-sync" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ daily at 05:50 → factory's project list into jkrumm.com and GitHub About; log: ~/Library/Logs/presence-sync.log"
presence-sync-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.presence-sync.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.presence-sync.json"; \
	echo "  ✓ presence-sync torn down (unloaded, plist and jobrun state removed)"
presence-sync-run:
	@bun $(DOTFILES_DIR)/scripts/presence-sync
presence-sync-test:
	@bun test $(DOTFILES_DIR)/scripts/presence-sync.test.ts

# The daily door check (scripts/door-check.ts): every agent door's status command in config/doors.yaml, exit codes only; a red
# door fails the jobrun run. Dev host only: the doors are the mini's. `door-check-run` probes them once now.
.PHONY: door-check-setup door-check-teardown door-check-run door-check-test
door-check-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — door-check skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/door-check.ts"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.door-check" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ daily at 06:30 → every door in config/doors.yaml; log: ~/Library/Logs/door-check.log"
door-check-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.door-check.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.door-check.json"; \
	echo "  ✓ door-check torn down (unloaded, plist and jobrun state removed)"
door-check-run:
	@bun $(DOTFILES_DIR)/scripts/door-check.ts
door-check-test: ## Hermetic suite for scripts/door-check.ts (stub doors)
	@bun test $(DOTFILES_DIR)/scripts/door-check.test.ts
CHECK_SERIAL += door-check-test

# The 4-hourly sweep (docs/disk.md): the bun-tmp, ktrace, node-cache and colima-trim steps, between the daily 04:40 runs.
disk-sweep-fstrim-setup:
	@mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.disk-sweep-fstrim" PLIST_DIR="$(DOTFILES_DIR)/scripts"
	@echo "    ↳ every 4 h at :15 → abandoned bun extractions, Instruments traces and the Node compile cache cap in \$$TMPDIR, fstrim the Colima data disk; log: ~/Library/Logs/disk-sweep.log"
disk-sweep-fstrim-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.disk-sweep-fstrim.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.disk-sweep-fstrim.json"; \
	echo "  ✓ disk-sweep-fstrim torn down (unloaded, plist and jobrun state removed)"

# The external volume contract (docs/external-ssd.md). The unlock job is installed by `make setup` (step
# `_setup-external-volume`) on the mini once config/external-volume.json says attached=true, and is a no-op until then.
.PHONY: external-volume-unlock-setup external-volume-unlock-teardown external-volume-check volume-gate-test
.PHONY: _setup-external-volume
# `make setup` converges the unlock job on the mini once the volume is adopted (attached=true), so a pull of the
# architecture row never leaves doctor red for want of the agent. Elsewhere, or while unattached: nothing.
_setup-external-volume:
	@if [ "$(SECRETS_BACKEND)" = "cache" ] && [ "$$(jq -r '.attached' "$(DOTFILES_DIR)/config/external-volume.json" 2>/dev/null)" = "true" ]; then \
		$(MAKE) --no-print-directory external-volume-unlock-setup; \
	fi
external-volume-unlock-setup:
	@mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.external-volume-unlock" PLIST_DIR="$(DOTFILES_DIR)/scripts"
	@echo "    ↳ at load, on mount and every 120 s → unlock the external volume if it is present but locked; log: ~/Library/Logs/external-volume-unlock.log"
external-volume-unlock-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.external-volume-unlock.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.external-volume-unlock.json"; \
	echo "  ✓ external-volume-unlock torn down (unloaded, plist and jobrun state removed)"
external-volume-check: ## Read-only: the external volume's state (silent while config/external-volume.json says attached=false)
	@bash $(DOTFILES_DIR)/scripts/external-volume-check.sh; rc=$$?; [ $$rc -le 2 ] || exit $$rc
volume-gate-test: ## Hermetic test for the volume gate, the unlock job and the check (a stub diskutil, a temp dir as the volume)
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/lib/volume-gate.sh $(DOTFILES_DIR)/scripts/external-volume-unlock.sh $(DOTFILES_DIR)/scripts/external-volume-check.sh $(DOTFILES_DIR)/scripts/volume-gate.test.sh $(DOTFILES_DIR)/scripts/external-volume-share.sh $(DOTFILES_DIR)/scripts/external-volume-share.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/volume-gate.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/external-volume-share.test.sh

.PHONY: cargo-target-seed-test
cargo-target-seed-test: ## Hermetic test for cargo-target-seed (a temp git repo, a fake toolchain): the touch rule, the key, fallback, build, prune
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/cargo-target-seed.sh $(DOTFILES_DIR)/scripts/cargo-target-seed.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/cargo-target-seed.test.sh

# One storage page: shares, mounts, free space, the keepalive's grade, the external volume, the mirror and the restic age
# (docs/storage.md §Status). Read-only and bounded. `ARGS=--json` is the contract the Tinycast command reads.
.PHONY: storage-status storage-status-test
storage-status: ## Shares, mounts, free space, mirror and backup age (ARGS=--json for the contract, --no-remote skips Kuma)
	@bash $(DOTFILES_DIR)/scripts/storage-status.sh $(ARGS)
# The storage map (docs/storage.yaml, the file docs/storage.md points at): parses, and holds the shape the prose names.
storage-yaml-test: ## Parse docs/storage.yaml, the storage map: disks, classes, copies, no host name
	@bun test $(DOTFILES_DIR)/scripts/storage-yaml.test.ts
CHECK_SERIAL += storage-yaml-test

storage-status-test: ## Hermetic test for storage-status.sh (fake mount table, hanging-stat fixture, jq contract check)
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/storage-status.sh $(DOTFILES_DIR)/scripts/storage-status.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/storage-status.test.sh

.PHONY: colima-mounts-test
colima-mounts-test: ## The mini VM's mounts writer (colima/apply-mounts.sh) against a temp colima.yaml
	@shellcheck -S warning $(DOTFILES_DIR)/colima/apply-mounts.sh $(DOTFILES_DIR)/colima/apply-mounts.test.sh
	@/bin/bash $(DOTFILES_DIR)/colima/apply-mounts.test.sh

.PHONY: colima-dns-test
colima-dns-test: ## The default VM's resolver derivation (colima/vm-dns*.sh, apply-provision.sh) against temp files and stubs
	@shellcheck -S warning $(DOTFILES_DIR)/colima/vm-dns.sh $(DOTFILES_DIR)/colima/vm-dns-guest.sh $(DOTFILES_DIR)/colima/apply-provision.sh $(DOTFILES_DIR)/colima/vm-dns.test.sh
	@/bin/bash $(DOTFILES_DIR)/colima/vm-dns.test.sh

.PHONY: colima-socket-test
colima-socket-test: ## The docker-socket daemon's converge (scripts/colima-socket.sh) with launchctl and sudo stubbed
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/colima-socket.sh $(DOTFILES_DIR)/scripts/colima-socket.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/colima-socket.test.sh

.PHONY: colima-mounts-check-test
colima-mounts-check-test: ## The running VM's mounts against colima/mounts.mini.txt (colima/mounts-check.sh) with a stub colima
	@shellcheck -S warning $(DOTFILES_DIR)/colima/mounts-check.sh $(DOTFILES_DIR)/colima/mounts-check.test.sh
	@/bin/bash $(DOTFILES_DIR)/colima/mounts-check.test.sh

# Hourly restart of a leaking fseventsd (memory > 1.5 GB, or CPU >= 150 % for 10 min): 2.1 GB at 260 % CPU after 5 days
# put the dev host into swap thrash on 2026-11-12 (issue 870). The restart is `sudo -n killall fseventsd`, one line of the
# sudoers list below (make sudoers-install). Until it is installed the job logs "sudoers rule is not installed" and exits 0.
# Dev host only; converged by `make setup`. Teardown removes the jobrun state file too.
.PHONY: fseventsd-watch-setup fseventsd-watch-teardown fseventsd-watch-dry fseventsd-watch-test
fseventsd-watch-setup:
	@mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.fseventsd-watch" PLIST_DIR="$(DOTFILES_DIR)/scripts"
	@echo "    ↳ hourly at :10 → restart fseventsd past 1.5 GB or 10 min at 150 % CPU; log: ~/Library/Logs/fseventsd-watch.log"
fseventsd-watch-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.fseventsd-watch.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.fseventsd-watch.json"; \
	echo "  ✓ fseventsd-watch torn down (unloaded, plist and jobrun state removed)"
fseventsd-watch-dry: ## Decide now and print what the fseventsd job would do (never restarts anything)
	@bash $(DOTFILES_DIR)/scripts/fseventsd-watch.sh --dry-run
fseventsd-watch-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/fseventsd-watch.sh $(DOTFILES_DIR)/scripts/fseventsd-watch.test.sh $(DOTFILES_DIR)/scripts/lib/fseventsd-mem.sh $(DOTFILES_DIR)/scripts/lib/sudo-listed.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/fseventsd-watch.test.sh

# The mini's root commands that need no password (scripts/sudoers.d/factory-host, docs/global-reference.md). The install is
# the owner's: the mini's sudo password is MacBook-only, so it runs as ONE root invocation fed from there:
#   op read "op://Private/mac-mini-server/password" --account tkrumm | ssh mini 'cd ~/SourceRoot/dotfiles && SUDO="sudo -S" make sudoers-install'
# NOT in `make setup`: a converge never needs sudo for it. `make doctor` WARNs when the host differs from the list.
.PHONY: sudoers-install sudoers-check sudoers-test disk-images-restart
disk-images-restart: ## Mini: end a hung hdiutil or diskutil call (restarts hdiejectd, diskimages-helper, storagekitd without a password)
	@bash $(DOTFILES_DIR)/scripts/disk-images-restart.sh
sudoers-install: ## Install the passwordless root list into /etc/sudoers.d (the dev host; needs sudo once: the owner runs it)
	@bash $(DOTFILES_DIR)/scripts/sudoers.sh install
sudoers-check: ## Read-only: every line of the list runs without a password, nothing extra; exit 1 names what is missing
	@bash $(DOTFILES_DIR)/scripts/sudoers.sh check
sudoers-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/sudoers.sh $(DOTFILES_DIR)/scripts/sudoers.test.sh $(DOTFILES_DIR)/scripts/lib/sudo-listed.sh $(DOTFILES_DIR)/scripts/sudoers.d/factory-host-share $(DOTFILES_DIR)/scripts/disk-images-restart.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/sudoers.test.sh

# Spotlight is off on the mini altogether (issue 1273, docs/spotlight.md; the owner ran `sudo mdutil -a -i off`).
# `spotlight-check` is the heartbeat's component: FAIL when indexing is on again on any volume (a macOS update can do it).
.PHONY: spotlight-check spotlight-load spotlight-test
spotlight-check: ## Is Spotlight indexing off on every volume? Read-only; exit 1 = a volume has it on
	@bash $(DOTFILES_DIR)/scripts/spotlight-check.sh check
spotlight-load: ## The Spotlight and file-event daemons' CPU as a share of one core over SECS (default 60)
	@bash $(DOTFILES_DIR)/scripts/spotlight-check.sh load $(SECS)
spotlight-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/spotlight-check.sh $(DOTFILES_DIR)/scripts/spotlight-check.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/spotlight-check.test.sh

# The dev host's steady background waste (issue 1376, docs/host-waste.md): orphaned sleeps, tailscaled CPU, Photos analysis,
# sshd sessions. `make doctor` shows each as a WARN line; nothing fails. `photos-analysis-off` is the one standing fix and runs in `make setup`.
.PHONY: host-waste-check host-waste-test photos-analysis-off host-cpu
host-waste-check: ## The dev host's waste checks, one line each (orphaned sleeps, tailscaled CPU, Photos analysis, sshd sessions, git fsmonitor daemons, temp-folder orphans); a WARN never fails
	@for c in orphan-sleeps tailscaled mediaanalysisd sshd-sessions bun-clone fsmonitor tmp-orphans; do bash $(DOTFILES_DIR)/scripts/host-waste-check.sh $$c || true; done
host-waste-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/host-waste-check.sh $(DOTFILES_DIR)/scripts/host-waste-check.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/host-waste-check.test.sh
photos-analysis-off: ## Dev host: keep Photos analysis (mediaanalysisd, photoanalysisd) off; the nightly export reads the library without it
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then echo "    · not the dev host (backend=$${BACKEND:-unset}) — photos analysis left alone"; exit 0; fi; \
	out=$$(bash $(DOTFILES_DIR)/scripts/host-waste-check.sh fix-mediaanalysisd) || { echo "    ✗ $$out"; exit 1; }; echo "    ✓ $$out"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.photos-analysis-stop" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ every 5 min → SIGSTOP on a running mediaanalysisd (the disable only applies at the next login); log: ~/Library/Logs/photos-analysis-stop.log"
host-cpu: ## The host daemons' CPU in cores over SECS (default 300): Photos analysis, Spotlight, XProtect, syspolicyd, tailscaled, rclone, kernel_task
	@bash $(DOTFILES_DIR)/scripts/host-waste-check.sh cpu $(SECS)

# The file-churn recorder (issue 4595, docs/remote-dev.md §File churn): one row every 600 s of system CPU share, fseventsd and the
# busiest processes with their parents, so a change to the churn has a before and an after from the host's own rows.
.PHONY: host-churn host-churn-setup host-churn-teardown host-churn-test
host-churn: ## System CPU share, fseventsd cores and the busiest processes over the last MINUTES (default 60) of the recorder's rows
	@bash $(DOTFILES_DIR)/scripts/host-churn.sh report $(MINUTES)
host-churn-setup: ## Dev host and MacBook: install the churn recorder, one row every 600 s (LaunchAgent com.jkrumm.host-churn)
	@mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.host-churn" PLIST_DIR="$(DOTFILES_DIR)/scripts"
	@echo "    ↳ every 600 s → a row in ~/Library/Logs/host-churn.tsv; read it with make host-churn MINUTES=60"
host-churn-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.host-churn.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.host-churn.json"; \
	echo "  ✓ host-churn torn down (unloaded, plist and jobrun state removed; the log stays)"
host-churn-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/host-churn.sh $(DOTFILES_DIR)/scripts/host-churn.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/host-churn.test.sh

# The VPS's step caches (issue 4595): its disk read 81 %. The mini trims bun's install cache there over ssh when the disk is over 75 %.
.PHONY: vps-steps-trim vps-steps-trim-setup vps-steps-trim-teardown vps-steps-trim-test
vps-steps-trim: ## Trim the VPS's step caches now if its disk is over 75 % (ARGS=--dry-run says what it would remove)
	@bash $(DOTFILES_DIR)/scripts/vps-steps-trim.sh $(ARGS)
vps-steps-trim-setup: ## Dev host: install the hourly job that trims the VPS's step caches over 75 % disk
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then echo "    · not the dev host (backend=$$${BACKEND:-unset}) — vps-steps-trim skipped"; exit 0; fi; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.vps-steps-trim" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ hourly → ~/factory-steps/.cache/bun on the VPS is emptied when its disk is over 75 % and no bun runs; log: ~/Library/Logs/vps-steps-trim.log"
vps-steps-trim-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.vps-steps-trim.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.vps-steps-trim.json"; \
	echo "  ✓ vps-steps-trim torn down (unloaded, plist and jobrun state removed)"
vps-steps-trim-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/vps-steps-trim.sh $(DOTFILES_DIR)/scripts/vps-steps-trim.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/vps-steps-trim.test.sh

# The MacBook's steps folder and VM disk (issue 4595): read-only, run by runner-mode-setup, WARN lines never fail.
.PHONY: steps-host-check steps-host-check-test
steps-host-check: ## MacBook: Spotlight off on the volume of ~/.factory-steps, the steps VM's disk, the folder's size (WARN only)
	@for c in indexing vm-disk folder; do bash $(DOTFILES_DIR)/scripts/steps-host-check.sh $$c || true; done
steps-host-check-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/steps-host-check.sh $(DOTFILES_DIR)/scripts/steps-host-check.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/steps-host-check.test.sh

# kern.maxvnodes trial (issue 1059): the vnode table sat at its ceiling (263168 of 263168) on the dev host, so every new
# file open recycled a vnode and the kernel burned CPU in class `system`. A root LaunchDaemon sets MAXVNODES (2x the
# default) at every boot. Root-only, and the mini's sudo password is MacBook-only: the owner installs it once through
# ask-human, the MacBook piping the password into ONE root invocation (SUDO='sudo -S' reads a single stdin line):
#   ask-human ask 'raise kern.maxvnodes (issue 1059 trial)' --cmd 'op read "op://Private/mac-mini-server/password" --account tkrumm | ssh mini "cd ~/SourceRoot/dotfiles && SUDO=\"sudo -S\" make maxvnodes-install"'
# NOT in `make setup`, so a converge never needs sudo for a trial. Rollback: `make maxvnodes-teardown` (same route); it
# restores MAXVNODES_DEFAULT live and removes the daemon, so the next boot is stock again. Docs: docs/architecture.md.
MAXVNODES ?= 526336
MAXVNODES_DEFAULT ?= 263168
MAXVNODES_DAEMON := /Library/LaunchDaemons/com.jkrumm.maxvnodes.plist
SUDO ?= sudo
.PHONY: maxvnodes-install maxvnodes-teardown maxvnodes-status
maxvnodes-install: ## Raise kern.maxvnodes now and at every boot (needs sudo: run through ask-human)
	@TMP=$$(mktemp); trap 'rm -f "$$TMP"' EXIT; chmod 0644 "$$TMP"; \
	sed "s|__MAXVNODES__|$(MAXVNODES)|g" "$(DOTFILES_DIR)/launchd/com.jkrumm.maxvnodes.plist.template" > "$$TMP"; \
	plutil -lint "$$TMP" >/dev/null || { echo "  ✗ plist lint failed — nothing installed"; exit 1; }; \
	$(SUDO) /bin/sh -c 'install -m 0644 -o root -g wheel "$$1" "$$2" || exit 1; \
		launchctl bootout system "$$2" 2>/dev/null; launchctl bootstrap system "$$2" 2>/dev/null; \
		sysctl -w kern.maxvnodes=$(MAXVNODES) >/dev/null' sh "$$TMP" "$(MAXVNODES_DAEMON)" || { echo "  ✗ root step failed"; exit 1; }; \
	NOW=$$(sysctl -n kern.maxvnodes); \
	[ "$$NOW" = "$(MAXVNODES)" ] || { echo "  ✗ kern.maxvnodes is $$NOW, not $(MAXVNODES) — the trial would measure a no-op"; exit 1; }; \
	launchctl print system/com.jkrumm.maxvnodes >/dev/null 2>&1 \
		|| { echo "  ✗ daemon not loaded — the ceiling is raised now but would not survive a reboot"; exit 1; }; \
	$(MAKE) --no-print-directory maxvnodes-status
maxvnodes-teardown: ## Roll back the trial: restore the stock ceiling and remove the daemon (needs sudo: run through ask-human)
	@$(SUDO) /bin/sh -c 'launchctl bootout system "$$1" 2>/dev/null; rm -f "$$1"; sysctl -w kern.maxvnodes=$(MAXVNODES_DEFAULT) >/dev/null' sh "$(MAXVNODES_DAEMON)" \
		|| { echo "  ✗ root step failed"; exit 1; }; \
	echo "  ✓ maxvnodes daemon removed, ceiling back to $(MAXVNODES_DEFAULT) (the kernel never shrinks live vnodes, only the cap)"; \
	$(MAKE) --no-print-directory maxvnodes-status
maxvnodes-status: ## kern.num_vnodes vs kern.maxvnodes and whether the boot daemon is installed (read-only)
	@N=$$(sysctl -n kern.num_vnodes); M=$$(sysctl -n kern.maxvnodes); \
	PCT=$$((N * 100 / M)); \
	if [ -f "$(MAXVNODES_DAEMON)" ]; then D="boot daemon installed"; else D="no boot daemon (stock)"; fi; \
	if [ "$$N" -ge "$$M" ]; then S="✗ table FULL"; else S="· below the ceiling"; fi; \
	echo "  $$S: kern.num_vnodes=$$N of kern.maxvnodes=$$M ($${PCT}%) — $$D"

# The end-to-end probe for the job -> ntfy chain (docs/background-jobs.md §Canary). Dev host
# only. Converged by `make setup`. Teardown removes its state file too, or
# jobs-grade would grade the retired label `unloaded` forever.
.PHONY: jobrun-canary-setup jobrun-canary-teardown
jobrun-canary-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — jobrun-canary skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/jobrun-canary.ts"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.jobrun-canary" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ every 300s → exit 1 unless config/jobrun-canary.json is healthy; log: ~/Library/Logs/jobrun-canary.log"
jobrun-canary-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.jobrun-canary.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.jobrun-canary.json"; \
	echo "  ✓ jobrun-canary torn down (unloaded, plist and jobrun state removed)"

# herdr-core (`hc`): upstream's own app, Herdr Core.app, installed by the OFFICIAL installer and updated only by
# `hc update` (make herdr-core-update). Spec: docs/herdr-core.md §How the core runs now.
#   mini    a STARTER LaunchAgent (com.jkrumm.herdr-core, RunAtLoad, never KeepAlive): `serve` outside ssh detaches into
#           upstream's own one-shot launchd job and the starter exits 0; the detached process is the core. Bootstrapped only
#           when not loaded; never bootout (ends nothing, but a reload buys nothing), never kickstarted.
#   MacBook no job: the Herdr app starts the core through the same launchd path. setup only installs the bundle.
# The launcher below is NOT the core's any more: it is the Full Disk Access umbrella for LaunchAgents that call `op`
# (opbackup, docs/tcc.md pattern "Launcher"); the file name and path are kept because the grant is keyed on them.
LAUNCHER_BIN := $(HOME)/.local/libexec/herdr-core-launcher
CORE_APP := $(HOME)/.local/share/herdr-core/active/Herdr Core.app
CORE_INSTALLER := https://releases.herdr.dev/core/install.sh
.PHONY: herdr-core-setup herdr-core-teardown herdr-core-status herdr-core-update herdr-core-launcher herdr-core-test
# The opbackup launcher: ad-hoc signed with a fixed identifier and an explicit identifier-only designated requirement.
# Rebuilt only when its source hash or signing mode changes (a rebuild may need a re-grant, so never run it casually).
herdr-core-launcher:
	@LAUNCHER_BIN="$(LAUNCHER_BIN)" DOTFILES_DIR="$(DOTFILES_DIR)" bash "$(DOTFILES_DIR)/scripts/herdr-core-launcher-build.sh"
herdr-core-setup:
	@mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs" "$(HOME)/.local/bin"; \
	CFG="$(HOME)/.config/herdr-core/config.toml"; mkdir -p "$$(dirname "$$CFG")"; \
	if [ -L "$$CFG" ] && [ "$$(readlink "$$CFG")" = "$(DOTFILES_DIR)/config/herdr-core/config.toml" ]; then echo "    · core config linked"; \
	elif [ -e "$$CFG" ] || [ -L "$$CFG" ]; then echo "    ! $$CFG exists and is not ours: left alone, tracked settings not applied"; \
	else ln -s "$(DOTFILES_DIR)/config/herdr-core/config.toml" "$$CFG" && echo "    ✓ core config linked (applies at the next core restart)"; fi; \
	BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	for b in herdr-core hc; do \
		L="$(HOME)/.local/bin/$$b"; T=$$(readlink "$$L" 2>/dev/null); \
		case "$$T" in "$(DOTFILES_DIR)"/*) rm -f "$$L"; echo "    ✓ removed ~/.local/bin/$$b (a link into this repo: the retired client guard)";; esac; \
	done; \
	if [ ! -d "$(CORE_APP)" ]; then \
		for b in herdr-core hc; do \
			L="$(HOME)/.local/bin/$$b"; T=$$(readlink "$$L" 2>/dev/null); \
			case "$$T" in /opt/homebrew/*|*/Cellar/*) rm -f "$$L"; echo "    ✓ removed ~/.local/bin/$$b (a link into Homebrew: the installer must not write through it)";; esac; \
		done; \
		D="$$(mktemp -d)"; \
		curl -fsSL "$(CORE_INSTALLER)" -o "$$D/install.sh" && env -u HC_INSTALL_DIR sh "$$D/install.sh"; rc=$$?; rm -rf "$$D"; \
		{ [ "$$rc" = 0 ] && [ -d "$(CORE_APP)" ]; } || { echo "    ✗ the official installer failed or left no Herdr Core.app (rc=$$rc)"; exit 1; }; \
		echo "    ✓ Herdr Core.app installed by the official installer (it starts no core)"; \
	else \
		echo "    · Herdr Core.app present ($$("$(HOME)/.local/bin/hc" --version 2>/dev/null))"; \
	fi; \
	UID_=$$(id -u); \
	for old in com.jkrumm.herdr-core-update $$( [ "$$BACKEND" = cache ] || echo com.jkrumm.herdr-core ); do \
		if [ -f "$(LAUNCHAGENTS)/$$old.plist" ] || launchctl print "gui/$$UID_/$$old" >/dev/null 2>&1; then \
			launchctl bootout "gui/$$UID_/$$old" 2>/dev/null || true; \
			rm -f "$(LAUNCHAGENTS)/$$old.plist"; \
			echo "    ✓ $$old removed (retired here)"; \
		fi; \
	done; \
	rm -f "$(JOBRUN_STATE_DIR)/com.jkrumm.herdr-core-update.json"; \
	if [ "$$BACKEND" = cache ]; then \
		DST="$(LAUNCHAGENTS)/com.jkrumm.herdr-core.plist"; TMP="$$(mktemp)"; TARGET="gui/$$UID_/com.jkrumm.herdr-core"; \
		sed -e "s|__HOME__|$(HOME)|g" "$(DOTFILES_DIR)/scripts/com.jkrumm.herdr-core.plist.template" > "$$TMP" \
			&& plutil -lint "$$TMP" >/dev/null || { rm -f "$$TMP"; echo "    ✗ plist render failed"; exit 1; }; \
		if [ -f "$$DST" ] && diff -q "$$TMP" "$$DST" >/dev/null; then rm "$$TMP"; echo "    · com.jkrumm.herdr-core starter (up to date)"; \
		else mv "$$TMP" "$$DST" || { echo "    ✗ could not write $$DST"; exit 1; }; echo "    ✓ com.jkrumm.herdr-core starter written (a changed starter applies at the next login; no bootout, the core keeps running)"; fi; \
		if launchctl print "$$TARGET" >/dev/null 2>&1; then echo "    · starter already loaded (nothing started)"; \
		else launchctl bootstrap "gui/$$UID_" "$$DST" || { echo "    ✗ bootstrap failed"; exit 1; }; echo "    ✓ starter bootstrapped into gui/$$UID_ (RunAtLoad: starts the core only if none runs)"; \
			i=0; until bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh" >/dev/null; do i=$$((i+1)); [ $$i -gt 40 ] && break; sleep 0.5; done; fi; \
	fi; \
	if bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh" >/dev/null; then echo "    ↳ core up (launchd-born, socket answers)"; \
	else \
		echo "    ✗ core not up: $$(bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh")"; \
		[ "$$BACKEND" = cache ] || echo "    · the MacBook's core is started by the Herdr app, never by us: open the app"; \
		exit 1; \
	fi
	@bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh" >/dev/null && $(MAKE) --no-print-directory tcc-probe || true
# Removes the mini's starter. The core and its terminals keep running (the starter never supervised them).
herdr-core-teardown:
	@launchctl bootout "gui/$$(id -u)/com.jkrumm.herdr-core" 2>/dev/null || true; \
	rm -f "$(LAUNCHAGENTS)/com.jkrumm.herdr-core.plist"; \
	echo "  ✓ herdr-core starter removed (a running core and its terminals are untouched; on the MacBook: hc machine rm mini)"
herdr-core-clean-restart: ## MacBook: restart the core and holder with a clean environment; ends the programs in every terminal
	@zsh scripts/herdr-core-clean-restart.sh
herdr-core-status:
	@HC="$(HOME)/.local/bin/hc"; \
	echo "  hc $$("$$HC" --version 2>/dev/null || echo 'not installed')"; \
	if bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh" >/dev/null; then echo "  core_up: yes"; "$$HC" server status --json; \
	else echo "  core_up: NO — $$(bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh")"; fi; \
	python3 "$(DOTFILES_DIR)/scripts/hc-responsible.py"
# The OFFICIAL updater (`hc update`), run by hand in a quiet window: `hc ls` shows what is live. A core update can end
# programs inside terminals (upstream herdr-core #133); the terminals stay and hc-resume types `claude --resume` into them.
# There is no unattended job: the Herdr app also updates the cores of linked machines, a second updater would race it.
herdr-core-update: ## Update this machine's core (official hc update) after the preflight: new version, same signing requirement, no agent mid-turn (FORCE=1 overrides the last)
	@HC="$(HOME)/.local/bin/hc"; \
	bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh" >/dev/null || { echo "  ✗ core not up: $$(bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh")"; exit 1; }; \
	bash "$(DOTFILES_DIR)/scripts/herdr-core-preflight.sh"; pre=$$?; \
	[ "$$pre" != 3 ] || exit 0; \
	[ "$$pre" = 0 ] || { echo "  ✗ preflight stopped the update (rc=$$pre)"; exit 1; }; \
	req0=$$(codesign -dr - "$(CORE_APP)" 2>&1 | grep '^designated'); \
	v0=$$("$$HC" --version); n0=$$("$$HC" ls | jq '.terminals | length'); \
	echo "  before: $$v0, $$n0 live terminal(s)"; \
	out=$$("$$HC" update 2>&1); rc=$$?; echo "$$out"; \
	[ "$$rc" = 0 ] || { echo "  ✗ hc update failed (rc=$$rc)"; exit 1; }; \
	if printf '%s' "$$out" | grep -qi 'again'; then echo "  · hc asked to run again"; "$$HC" update || { echo "  ✗ second hc update failed"; exit 1; }; fi; \
	i=0; until bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh" >/dev/null; do i=$$((i+1)); \
		if [ $$i -gt 20 ] && [ -z "$$repaired" ] && launchctl print "gui/$$(id -u)/com.jkrumm.herdr-core" >/dev/null 2>&1; then \
			echo "  · the restarted core is a stray (a linked machine's connect won the race against launchd): hc server restart, programs keep running: $$(bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh")"; \
			"$$HC" server restart >/dev/null 2>&1; repaired=1; i=0; \
		fi; \
		[ $$i -gt 120 ] && { echo "  ✗ core not up after the update: $$(bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh")"; exit 1; }; sleep 0.5; done; \
	[ -z "$$repaired" ] || echo "  ✓ core restarted without ending programs, launchd-born now"; \
	v1=$$("$$HC" --version); n1=$$("$$HC" ls | jq '.terminals | length'); \
	echo "  after:  $$v1, $$n1 live terminal(s)"; \
	[ "$$n0" = "$$n1" ] || { echo "  ✗ terminal count changed ($$n0 -> $$n1)"; exit 1; }; \
	python3 "$(DOTFILES_DIR)/scripts/hc-responsible.py" || echo "  · see the lines above: old holders end with their terminals, an inherited environment needs make herdr-core-clean-restart"; \
	req1=$$(codesign -dr - "$(CORE_APP)" 2>&1 | grep '^designated'); \
	[ "$$req0" = "$$req1" ] || { echo "  ✗ signing requirement changed during the update: re-grant Full Disk Access on $(CORE_APP) at the machine's screen"; exit 1; }; \
	echo "  · signing requirement unchanged; probing Full Disk Access"
# Its own recipe line on purpose: `make -n` executes any line containing $(MAKE), which would run the update above.
	@$(MAKE) --no-print-directory tcc-probe || { echo "  ✗ tcc-probe failed after the update (docs/tcc.md)"; exit 1; }
	@echo "  ✓ core up, terminals kept, Full Disk Access holds. Next: ~/Library/Logs/hc-resume.log (programs the update ended are resumed); MacBook: make op-tcc-probe"

.PHONY: tcc-check tcc-check-test tcc-probe op-tcc-probe
tcc-check: ## Read-only: flag a LaunchAgent program (ad-hoc signed / versioned path) that has no durable file-access grant (docs/tcc.md)
	@bash $(DOTFILES_DIR)/scripts/tcc-check.sh
tcc-probe: ## Live proof (fresh hc run terminal) that Herdr Core.app's Full Disk Access grant holds, plus who is responsible for the core and holders
	@HC="$(HOME)/.local/bin/hc"; \
	bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh" >/dev/null || { echo "  ✗ no launchd-born core is up: $$(bash "$(DOTFILES_DIR)/scripts/lib/core-up.sh")"; exit 1; }; \
	BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	CMD='ls ~/Documents ~/Desktop ~/Downloads >/dev/null'; \
	[ "$$BACKEND" != op ] || CMD="$$CMD && ls ~/Library/Group\ Containers/2BUA8C4S2C.com.1password >/dev/null"; \
	out=$$("$$HC" run --timeout 20 "$$CMD && echo FDA_O\"\"K" 2>&1); \
	case "$$out" in *FDA_OK*) echo "  ✓ a core terminal reaches the protected folders$$([ "$$BACKEND" != op ] || echo ' and the 1Password container')";; \
	*) echo "  ✗ blocked or failed: $$out"; \
	   echo "    one-time human step on THIS machine (docs/tcc.md §One-time grants): System Settings > Privacy & Security > Full Disk Access > add"; \
	   echo "    $(CORE_APP)"; \
	   echo "    and answer the Local Network and microphone prompts at the machine's screen; the probe runs in a fresh terminal (hc run)"; exit 1;; esac; \
	python3 "$(DOTFILES_DIR)/scripts/hc-responsible.py" || { echo "  ✗ core or holder identity check failed, lines above (docs/herdr-core.md §How the core runs now)"; exit 1; }
op-tcc-probe: ## MacBook acceptance check: op read in a core terminal raises no AppData dialog (covered by the Herdr Core.app grant); re-run after make herdr-core-update
	@bash $(DOTFILES_DIR)/scripts/op-tcc-probe.sh
tcc-check-test: ## Hermetic test for tcc-check
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/tcc-check.sh $(DOTFILES_DIR)/scripts/tcc-check.test.sh $(DOTFILES_DIR)/scripts/herdr-core-launcher-build.sh $(DOTFILES_DIR)/scripts/herdr-core-launcher-build.test.sh
	@bash $(DOTFILES_DIR)/scripts/tcc-check.test.sh
	@bash $(DOTFILES_DIR)/scripts/herdr-core-launcher-build.test.sh

herdr-core-test: ## Hermetic tests: the core-up definition, core-health (stray, responsibility, version parity) and hc-responsible
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/herdr-core-preflight.sh $(DOTFILES_DIR)/scripts/herdr-changelog.sh $(DOTFILES_DIR)/scripts/lib/core-up.sh $(DOTFILES_DIR)/scripts/lib/core-health.sh $(DOTFILES_DIR)/scripts/core-health.test.sh $(DOTFILES_DIR)/scripts/herdr-core-preflight.test.sh
	@bash $(DOTFILES_DIR)/scripts/core-health.test.sh
	@bash $(DOTFILES_DIR)/scripts/herdr-core-preflight.test.sh
	@python3 -W ignore $(DOTFILES_DIR)/scripts/hc-responsible.test.py

# The herdr-core event record: `events.subscribe` over `hc connect`, appended raw to
# ~/.local/share/herdr-events/YYYY-MM-DD.jsonl (data, never rotated). Dev host only; never starts a core.
.PHONY: hc-events-setup hc-events-teardown hc-events-status
hc-events-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — hc-events skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/hc-events.ts"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs" "$(HOME)/.local/share/herdr-events"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.hc-events" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	bash "$(DOTFILES_DIR)/scripts/agent-refresh.sh" com.jkrumm.hc-events "$(DOTFILES_DIR)/scripts/hc-events.ts" || exit 1; \
	echo "    ↳ KeepAlive → ~/.local/share/herdr-events/YYYY-MM-DD.jsonl; log: ~/Library/Logs/hc-events.log"
hc-events-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.hc-events.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; rm -f "$$PLIST"; \
	echo "  ✓ hc-events torn down (unloaded; the recorded data is kept)"
hc-events-status:
	@launchctl print "gui/$$(id -u)/com.jkrumm.hc-events" 2>/dev/null | grep -E "state =|pid =|runs =" || echo "  not loaded"; \
	tail -3 "$(HOME)/Library/Logs/hc-events.log" 2>/dev/null; ls -l "$(HOME)/.local/share/herdr-events/" 2>/dev/null | tail -3

# Claude session resume on herdr-core: types `claude --resume <id>` into a kept terminal's login shell
# after its program was lost (labels set by hooks/hc-session-label.ts). Dev host only; subscribes to the
# core and never starts one. docs/herdr-core.md.
.PHONY: hc-resume-setup hc-resume-teardown hc-resume-status
hc-resume-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — hc-resume skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/hc-resume.ts"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.hc-resume" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	bash "$(DOTFILES_DIR)/scripts/agent-refresh.sh" com.jkrumm.hc-resume "$(DOTFILES_DIR)/scripts/hc-resume.ts" "$(DOTFILES_DIR)/scripts/hc-events.ts" || exit 1; \
	echo "    ↳ KeepAlive; log: ~/Library/Logs/hc-resume.log"
hc-resume-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.hc-resume.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; rm -f "$$PLIST"; \
	echo "  ✓ hc-resume torn down (unloaded)"
hc-resume-status:
	@launchctl print "gui/$$(id -u)/com.jkrumm.hc-resume" 2>/dev/null | grep -E "state =|pid =|runs =" || echo "  not loaded"; \
	tail -3 "$(HOME)/Library/Logs/hc-resume.log" 2>/dev/null

.PHONY: hc-reap-test
hc-reap-test: ## Hermetic suite for hc-reap.py (fake hc/claude/core-up, real throwaway git repos)
	@python3 -W ignore $(DOTFILES_DIR)/scripts/hc-reap.test.py

# The herdr-core janitor (`rd reap`), every 30 min under jobrun. Dev host only; talks to the core through
# `hc connect` and never starts one. Teardown removes the jobrun state file too, or jobs-grade would grade
# the retired label `unloaded` forever.
.PHONY: hc-reap-setup hc-reap-teardown
hc-reap-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — hc-reap skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/hc-reap.py"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.hc-reap" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ every 30 min → rd reap; actions: ~/Library/Logs/hc-reap.log"
hc-reap-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.hc-reap.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.hc-reap.json"; \
	echo "  ✓ hc-reap torn down (unloaded, plist and jobrun state removed)"


# Nightly second local copy of the HomeLab's SSD share, HDD/fuji and HDD/Videos on the external volume
# (scripts/ext-mirror.py), mini only: `hl` (S3) pulls into <volume>/mirror/{ssd,fuji,videos}, behind the volume gate.
# docs/storage.md §EXT mirror.
.PHONY: ext-mirror-setup ext-mirror-teardown ext-mirror-run ext-mirror-status ext-mirror-test
ext-mirror-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — ext-mirror skipped"; exit 0; fi; \
	if [ "$$(jq -r '.attached // false' "$(DOTFILES_DIR)/config/external-volume.json" 2>/dev/null)" != "true" ]; then \
		echo "    · external volume not attached (config/external-volume.json) — ext-mirror skipped"; exit 0; fi; \
	command -v rclone >/dev/null 2>&1 || { echo "    ✗ rclone missing — brew bundle"; exit 1; }; \
	chmod +x "$(DOTFILES_DIR)/scripts/ext-mirror.py"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.ext-mirror" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ 05:00 daily, retried hourly to 22:00 while skipped or red → homelab ssd, hdd/fuji, hdd/Videos into <volume>/mirror (hl, behind the gate); log: ~/Library/Logs/ext-mirror.log"
ext-mirror-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.ext-mirror.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.ext-mirror.json"; \
	echo "  ✓ ext-mirror torn down (unloaded, plist and jobrun state removed; the mirror and its status file stay)"
ext-mirror-run: ## Run the EXT mirror once now (the nightly job's own run, foreground; ARGS=--dry-run or --check-now)
	@python3 $(DOTFILES_DIR)/scripts/ext-mirror.py $(ARGS)
ext-mirror-status: ## Last EXT mirror run: <volume>/mirror/.status.json, then the jobs-grade row
	@python3 $(DOTFILES_DIR)/scripts/ext-mirror.py --status; \
	jobs-grade 2>/dev/null | jq -r '.[] | select(.label=="com.jkrumm.ext-mirror") | "grade: \(.grade)"' 2>/dev/null || true
ext-mirror-test: ## Hermetic suites for ext-mirror.py (real volume gate on a stub diskutil, rclone alias as the HomeLab) and its age check
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/ext-mirror-check.sh $(DOTFILES_DIR)/scripts/ext-mirror-check.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/ext-mirror-check.test.sh
	@python3 -W ignore $(DOTFILES_DIR)/scripts/ext-mirror.test.py

# Daily listing of both HomeLab buckets for `hl find` (scripts/hl, verbs manifest and find). Dev host only: the manifest
# lives there. docs/storage.md §HomeLab files.
.PHONY: hl-manifest-setup hl-manifest-teardown hl-manifest-run hl-manifest-test
hl-manifest-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — hl-manifest skipped"; exit 0; fi; \
	command -v rclone >/dev/null 2>&1 || { echo "    ✗ rclone missing — brew bundle"; exit 1; }; \
	chmod +x "$(DOTFILES_DIR)/scripts/hl"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.hl-manifest" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ daily at 05:30 → hl manifest into ~/.local/state/hl/manifest.tsv; log: ~/Library/Logs/hl-manifest.log"
hl-manifest-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.hl-manifest.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.hl-manifest.json"; \
	echo "  ✓ hl-manifest torn down (unloaded, plist and jobrun state removed; the manifest stays)"
hl-manifest-run: ## Build the HomeLab file manifest once now (the daily job's own command, foreground)
	@bash $(DOTFILES_DIR)/scripts/hl manifest
hl-manifest-test: ## Hermetic suite for hl manifest and find (stub rclone and secrets-run)
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/hl $(DOTFILES_DIR)/scripts/hl-manifest.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/hl-manifest.test.sh
CHECK_SERIAL += hl-manifest-test

# MacWhisper's recorded meetings on the MacBook into the vault's Records/Meetings (scripts/macwhisper-export.ts). Dev host
# only: it holds the vault port and the door to the MacBook. Its suite is macwhisper-export-test.
.PHONY: macwhisper-export-setup macwhisper-export-teardown macwhisper-export-run
macwhisper-export-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — macwhisper-export skipped"; exit 0; fi; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.macwhisper-export" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ every 10 minutes → MacWhisper meetings into the vault's Records/Meetings; log: ~/Library/Logs/macwhisper-export.log"
macwhisper-export-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.macwhisper-export.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.macwhisper-export.json"; \
	echo "  ✓ macwhisper-export torn down (unloaded, plist and jobrun state removed; the notes stay)"
macwhisper-export-run: ## Export MacWhisper's meetings once now (the job's own command, foreground)
	@bun $(DOTFILES_DIR)/scripts/macwhisper-export.ts

# The shared headless Chrome for UI checks (scripts/shared-chrome.ts): one Chrome, DevTools on 127.0.0.1:9223,
# its own profile, one isolated context per agent. The job is loaded but not running; `shared-chrome ensure`
# starts it and its supervisor stops it when no context is left. Any machine. Log: ~/Library/Logs/shared-chrome.log.
.PHONY: shared-chrome-setup shared-chrome-teardown shared-chrome-status
shared-chrome-setup:
	@chmod +x "$(DOTFILES_DIR)/scripts/shared-chrome.ts"
	@mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.shared-chrome" PLIST_DIR="$(DOTFILES_DIR)/scripts"
	@echo "    ↳ on demand (shared-chrome ensure), idle 15 min; log: ~/Library/Logs/shared-chrome.log"
shared-chrome-teardown:
	@"$(DOTFILES_DIR)/scripts/shared-chrome.ts" stop >/dev/null 2>&1 || true; \
	PLIST="$(LAUNCHAGENTS)/com.jkrumm.shared-chrome.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; rm -f "$$PLIST"; \
	echo "  ✓ shared-chrome torn down (stopped, unloaded; the profile under ~/.local/share/shared-chrome is kept)"
shared-chrome-status: ## The shared headless Chrome: up/down, supervisor, one line per context
	@"$(DOTFILES_DIR)/scripts/shared-chrome.ts" status || true

# Test-browser janitor (scripts/browser-reap.py), every 30 min under jobrun: ends Playwright/puppeteer Chrome trees
# whose launcher is gone (ppid 1), temp profile, older than 30 min. Any machine. Log: ~/Library/Logs/browser-reap.log.
.PHONY: browser-reap-setup browser-reap-teardown browser-reap-run browser-reap-test opencode-agents-test claude-project-mcp-test
browser-reap-setup:
	@chmod +x "$(DOTFILES_DIR)/scripts/browser-reap.py"
	@mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.browser-reap" PLIST_DIR="$(DOTFILES_DIR)/scripts"
	@echo "    ↳ every 30 min → ends orphaned test-browser Chrome trees; log: ~/Library/Logs/browser-reap.log"
browser-reap-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.browser-reap.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.browser-reap.json"; \
	echo "  ✓ browser-reap torn down (unloaded, plist and jobrun state removed)"
browser-reap-run: ## Run the test-browser reaper once now (ARGS=--dry-run to only print the plan)
	@python3 $(DOTFILES_DIR)/scripts/browser-reap.py $(ARGS)
browser-reap-test: ## Hermetic suite for browser-reap.py (real orphaned sleepers, temp profile names)
	@python3 -W ignore $(DOTFILES_DIR)/scripts/browser-reap.test.py
opencode-agents-test: ## Hermetic suite for opencode-agents.py (the reviewer renders read-only on the sonnet rung)
	@python3 -I $(DOTFILES_DIR)/scripts/opencode-agents.test.py
claude-project-mcp-test: ## Hermetic suite for claude-project-mcp.sh (fixture .claude.json, fake claude)
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/claude-project-mcp.sh $(DOTFILES_DIR)/scripts/claude-project-mcp.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/claude-project-mcp.test.sh

# The apps page control endpoint (mini-apps/): status, start and stop of a registry service on 127.0.0.1:7797, the wake of a
# stopped door (Caddy's handle_errors, scripts/caddy-tailnet.sh) and the idle stop job. Dev host only. docs/mini-registry.md §Apps page.
MINI_APPS_LABEL      := com.jkrumm.mini-apps
MINI_APPS_IDLE_LABEL := com.jkrumm.mini-apps-idle

.PHONY: mini-apps-test mini-apps-setup mini-apps-restart mini-apps-teardown mini-apps-check
# its own line: the long CHECK_SERIAL list is the line every other change edits
CHECK_SERIAL += mini-apps-test
# runner mode: hermetic, every system tool stubbed
CHECK_SERIAL += runner-mode-test
CHECK_SERIAL += basalt-lab-install-test
mini-apps-test: ## bun test for the apps page endpoint and the idle stop
	@bun test $(DOTFILES_DIR)/mini-apps/
# setup reloads the endpoint (bootout, then bootstrap): launchd keeps the definition from the first load.
mini-apps-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — mini-apps skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/mini-apps/app.ts" "$(DOTFILES_DIR)/mini-apps/idle.ts"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="$(MINI_APPS_LABEL) $(MINI_APPS_IDLE_LABEL)" PLIST_DIR="$(DOTFILES_DIR)/mini-apps" || exit 1; \
	if $(LAUNCHD_OFF) "$(MINI_APPS_LABEL)"; then exit 0; fi; \
	launchctl bootout "gui/$$(id -u)/$(MINI_APPS_LABEL)" 2>/dev/null || true; \
	i=0; while launchctl print "gui/$$(id -u)/$(MINI_APPS_LABEL)" >/dev/null 2>&1; do \
		i=$$((i+1)); [ $$i -gt 40 ] && { echo "  ✗ old mini-apps job never went away"; exit 1; }; \
		sleep 0.25; \
	done; \
	launchctl bootstrap "gui/$$(id -u)" "$(LAUNCHAGENTS)/$(MINI_APPS_LABEL).plist" \
		|| { echo "  ✗ bootstrap failed"; exit 1; }; \
	echo "    ↳ KeepAlive → 127.0.0.1:7797; idle stop every 120 s; logs: ~/Library/Logs/mini-apps*.log"
mini-apps-restart:
	@launchctl kickstart -k "gui/$$(id -u)/$(MINI_APPS_LABEL)" \
		&& echo "  ✓ mini-apps restarted" \
		|| { echo "  ✗ mini-apps is not loaded — run: make mini-apps-setup"; exit 1; }
mini-apps-teardown:
	@for L in $(MINI_APPS_LABEL) $(MINI_APPS_IDLE_LABEL); do \
		PLIST="$(LAUNCHAGENTS)/$$L.plist"; launchctl unload "$$PLIST" 2>/dev/null || true; rm -f "$$PLIST"; \
	done; \
	rm -f "$(JOBRUN_STATE_DIR)/$(MINI_APPS_IDLE_LABEL).json"; \
	echo "  ✓ mini-apps torn down (unloaded, plists and jobrun state removed)"
mini-apps-check: ## The endpoint answers, refuses what it must, and the page reaches it (dev host; run after mini-apps-setup and make caddy-tailnet)
	@BASE="http://127.0.0.1:7797"; FAIL=0; \
	ok()  { echo "  ✓ $$1"; }; \
	bad() { echo "  ✗ $$1"; FAIL=1; }; \
	code() { curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$$@" 2>/dev/null || true; }; \
	[ "$$(code "$$BASE/healthz")" = "200" ] && ok "endpoint answers /healthz" || bad "endpoint not answering (make mini-apps-setup)"; \
	[ "$$(code "$$BASE/_apps/status")" = "200" ] && ok "GET /_apps/status -> 200" || bad "status did not return 200"; \
	[ "$$(code "$$BASE/_apps/start/no-such-service")" = "405" ] && ok "GET on a change -> 405" || bad "GET on a change did not return 405"; \
	[ "$$(code -X POST -H 'Origin: http://127.0.0.1:7797' "$$BASE/_apps/start/no-such-service")" = "404" ] && ok "unknown name -> 404" || bad "unknown name did not return 404"; \
	[ "$$(code -X POST -H 'Origin: https://evil.example' "$$BASE/_apps/stop/herdr-core")" = "403" ] && ok "cross-origin POST -> 403" || bad "cross-origin POST did not return 403"; \
	[ "$$(code -X POST -H 'Origin: http://127.0.0.1:7797' "$$BASE/_apps/stop/herdr-core")" = "403" ] && ok "stopping a core service -> 403" || bad "stopping a core service did not return 403"; \
	[ -r "$(BREW_PREFIX)/var/log/caddy-doors.log" ] && ok "door log exists and is readable" || echo "  - SKIP door log (make caddy-tailnet writes it)"; \
	exit $$FAIL

# The Kuma door (kuma-door/): one tailnet port (8795) through which the homelab's Uptime Kuma pulls
# the mini's service health — GET /h/<name> relays the loopback URL registered in
# kuma-door/registry.json. Dev host only. The ACL grant (tag:homelab -> tag:devhost, tcp:8795) and
# the tailscale-serve row live in dotfiles-private; the Kuma monitors are generated from the same
# registry (`make kuma-door-gen`, then sync.py --extra-config on the homelab).
KUMA_DOOR_LABEL      := com.jkrumm.kuma-door
KUMA_DOOR_GENERATED  ?= $(HOME)/SourceRoot/homelab/uptime-kuma/monitors.mini-door.generated.yaml

.PHONY: kuma-door-test kuma-door-setup kuma-door-restart kuma-door-teardown kuma-door-gen kuma-door-check
kuma-door-test: ## bun test for the Kuma door (door, registry validation, generator)
	@bun test $(DOTFILES_DIR)/kuma-door/

.PHONY: lenses-test
lenses-test: ## bun test for the /lenses skill's tool (stubs, index, check, views, workflow args)
	@bun test $(DOTFILES_DIR)/skills/lenses/

.PHONY: archify-test archify-update archify-patch-save
archify-test: ## The vendored archify carries config/archify/basalt.patch and renders basalt
	@$(DOTFILES_DIR)/scripts/archify-vendor.sh test

archify-update: ## Vendor upstream archify (ARCHIFY_REF=v3.3.5, default: stable manifest), re-apply basalt.patch
	@$(DOTFILES_DIR)/scripts/archify-vendor.sh update $(ARCHIFY_REF)

archify-patch-save: ## Rewrite config/archify/basalt.patch from skills/archify after re-doing the change on a new upstream
	@$(DOTFILES_DIR)/scripts/archify-vendor.sh save
# setup reloads the job (bootout, then bootstrap): launchd keeps the definition from the first load,
# so a changed plist only applies after a reload.
kuma-door-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — kuma-door skipped"; exit 0; fi; \
	bun -e 'import("$(DOTFILES_DIR)/kuma-door/registry").then((m) => m.loadRegistry())' || { echo "  ✗ kuma-door/registry.json is invalid"; exit 1; }; \
	chmod +x "$(DOTFILES_DIR)/kuma-door/door.ts"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="$(KUMA_DOOR_LABEL)" PLIST_DIR="$(DOTFILES_DIR)/kuma-door" || exit 1; \
	if $(LAUNCHD_OFF) "$(KUMA_DOOR_LABEL)"; then exit 0; fi; \
	launchctl bootout "gui/$$(id -u)/$(KUMA_DOOR_LABEL)" 2>/dev/null || true; \
	i=0; while launchctl print "gui/$$(id -u)/$(KUMA_DOOR_LABEL)" >/dev/null 2>&1; do \
		i=$$((i+1)); [ $$i -gt 40 ] && { echo "  ✗ old kuma-door job never went away"; exit 1; }; \
		sleep 0.25; \
	done; \
	launchctl bootstrap "gui/$$(id -u)" "$(LAUNCHAGENTS)/$(KUMA_DOOR_LABEL).plist" \
		|| { echo "  ✗ bootstrap failed"; exit 1; }; \
	echo "    ↳ KeepAlive → 127.0.0.1:$$(bun -e 'import("$(DOTFILES_DIR)/kuma-door/registry").then((m) => console.log(m.loadRegistry().port))'); logs: ~/Library/Logs/kuma-door.{out,err}.log"
kuma-door-restart:
	@bun -e 'import("$(DOTFILES_DIR)/kuma-door/registry").then((m) => m.loadRegistry())' || { echo "  ✗ kuma-door/registry.json is invalid — not restarting, the running door keeps serving"; exit 1; }
	@launchctl kickstart -k "gui/$$(id -u)/$(KUMA_DOOR_LABEL)" \
		&& echo "  ✓ kuma-door restarted (registry re-read)" \
		|| { echo "  ✗ kuma-door is not loaded — run: make kuma-door-setup"; exit 1; }
kuma-door-teardown:
	@PLIST="$(LAUNCHAGENTS)/$(KUMA_DOOR_LABEL).plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; rm -f "$$PLIST"; \
	echo "  ✓ kuma-door torn down (unloaded, plist removed)"
kuma-door-gen:
	@if [ ! -d "$$(dirname "$(KUMA_DOOR_GENERATED)")" ]; then \
		echo "  ✗ $$(dirname "$(KUMA_DOOR_GENERATED)") not found — is the homelab repo cloned?"; exit 1; fi
	@bun $(DOTFILES_DIR)/kuma-door/gen.ts --out "$(KUMA_DOOR_GENERATED)" \
		&& echo "  ✓ wrote $(KUMA_DOOR_GENERATED) — commit it in the homelab repo, then sync.py --extra-config"
kuma-door-check:
	@FAIL=0; \
	ok()  { echo "  ✓ $$1"; }; \
	bad() { echo "  ✗ $$1"; FAIL=1; }; \
	REG=$$(bun -e 'import("$(DOTFILES_DIR)/kuma-door/registry").then((m) => { const r = m.loadRegistry(); console.log(r.port + " " + r.services[0].name) })' 2>&1) \
		&& ok "registry valid" || { bad "registry invalid: $$REG"; exit 1; }; \
	PORT=$${REG%% *}; NAME=$${REG#* }; BASE="http://127.0.0.1:$$PORT"; \
	code() { curl -s -o /dev/null -w '%{http_code}' --max-time 8 "$$@" 2>/dev/null || true; }; \
	[ "$$(code "$$BASE/healthz")" = "200" ] && ok "door answers $$BASE/healthz" || bad "door not answering $$BASE/healthz (make kuma-door-setup)"; \
	[ "$$(code "$$BASE/h/$$NAME")" = "200" ] && ok "GET /h/$$NAME -> 200" || bad "GET /h/$$NAME did not return 200"; \
	[ "$$(code -X POST "$$BASE/h/$$NAME")" = "405" ] && ok "POST -> 405" || bad "POST did not return 405"; \
	[ "$$(code "$$BASE/h/no-such-service")" = "404" ] && ok "unknown name -> 404" || bad "unknown name did not return 404"; \
	SERVE="$(SECRETS_PRIVATE_REPO)/tailscale-serve.mini.conf"; \
	if [ ! -f "$$SERVE" ]; then echo "  - SKIP serve row ($(SECRETS_PRIVATE_REPO) absent)"; \
	elif awk -v p="$$PORT" '!/^#/ && $$1 == p { found = 1 } END { exit !found }' "$$SERVE"; then ok "tailscale-serve row for :$$PORT present"; \
	else bad "no tailscale-serve row for :$$PORT in $$SERVE"; fi; \
	if [ ! -d "$$(dirname "$(KUMA_DOOR_GENERATED)")" ]; then echo "  - SKIP generated file (homelab repo absent)"; \
	elif bun $(DOTFILES_DIR)/kuma-door/gen.ts --check "$(KUMA_DOOR_GENERATED)" 2>/dev/null; then ok "generated monitors match the registry"; \
	else bad "generated monitors differ or are missing — run: make kuma-door-gen"; fi; \
	exit $$FAIL

# Order caddy's boot behind the tailnet address it binds. NEEDS SUDO — caddy is
# a SYSTEM LaunchDaemon in /Library, so this cannot run unattended on the mini
# (the root password is deliberately MacBook-only). Drive it from the MacBook:
#
#   ROOT_PW=$$(op read "op://Private/mac-mini-server/password" --account tkrumm) && \
#     ssh mini "echo '$$ROOT_PW' | sudo -S -v && cd ~/SourceRoot/dotfiles && make caddy-boot-order"
#
# The problem it fixes, stated without inflation: caddy starts pre-login, the
# tailnet utun address is created at login by the Tailscale GUI app, and binding
# a not-yet-existent address makes Caddy abort the ENTIRE config — `.test` and
# metabase.iu-aws.de included. launchd's 10s KeepAlive retry means it self-heals
# ~10s later, so this is a bounded outage on every boot, not a dead machine.
# See caddy/caddy-wait-for-tailnet.sh.
#
# Re-run after any `brew upgrade caddy` or `brew services restart caddy` — brew
# regenerates the daemon plist and the change reverts SILENTLY, exactly like the
# Cloudflare DNS module that `make caddy-dns-build` reinstalls.
.PHONY: caddy-boot-order
caddy-boot-order:
	@WRAPPER=/usr/local/libexec/caddy-wait-for-tailnet.sh; \
	SRC="$(DOTFILES_DIR)/caddy/caddy-wait-for-tailnet.sh"; \
	DAEMON=$$($(BREW_SERVICE) plist caddy system 2>/dev/null); \
	if [ -z "$$DAEMON" ]; then \
		if brew services info caddy --json 2>/dev/null | grep -q '"loaded": *true'; then \
			DAEMON=$$($(BREW_SERVICE) expected caddy system); \
			echo "  ! caddy is loaded with no plist under either name — installing $${DAEMON##*/}"; \
		else \
			echo "  ✗ no caddy plist in /Library/LaunchDaemons under either name — is caddy installed as a brew service?"; exit 1; \
		fi; \
	fi; \
	LABEL=$${DAEMON##*/}; LABEL=$${LABEL%.plist}; \
	sudo mkdir -p /usr/local/libexec; \
	sudo install -o root -g wheel -m 0755 "$$SRC" "$$WRAPPER" \
		|| { echo "  ✗ could not install the wrapper (sudo)"; exit 1; }; \
	echo "  ✓ wrapper installed root-owned at $$WRAPPER"; \
	TMP=$$(mktemp); sed -e "s|__WRAPPER__|$$WRAPPER|g" -e "s|__LABEL__|$$LABEL|g" \
		"$(DOTFILES_DIR)/caddy/caddy.plist.template" > "$$TMP"; \
	plutil -lint "$$TMP" >/dev/null || { rm -f "$$TMP"; echo "  ✗ rendered plist is malformed"; exit 1; }; \
	if sudo cmp -s "$$TMP" "$$DAEMON" 2>/dev/null; then \
		rm -f "$$TMP"; echo "  · caddy daemon already ordered behind the tailnet address"; \
	else \
		sudo cp "$$TMP" "$$DAEMON" && sudo chown root:wheel "$$DAEMON" && sudo chmod 644 "$$DAEMON"; \
		rm -f "$$TMP"; \
		sudo launchctl bootout system "$$DAEMON" 2>/dev/null || true; \
		sudo launchctl bootstrap system "$$DAEMON" \
			&& echo "  ✓ caddy daemon re-bootstrapped through the wrapper" \
			|| $(MAKE) --no-print-directory _daemon-running-or-fail SERVICE=caddy; \
	fi; \
	echo "  ↳ verify: sudo launchctl print system/$$LABEL | grep -E 'state|program'"; \
	echo "    and after any brew upgrade of caddy, re-run this AND make caddy-dns-build"

# Start Obsidian at login on the dev host. Not a nicety: `/brain` and Hermes's
# obsidian skill reach the vault through obsidian-cli, and that CLI is a CLIENT
# of the running app — it talks to ~/.obsidian-cli.sock and exits 1 with "make
# sure Obsidian is running" when the app is down, `obsidian version` included
# (verified 2026-07-31). A closed Obsidian is therefore a closed agent door —
# yet Obsidian was not a login item at all, and the running instance had been
# started by hand 2.5 days after the last boot.
# See obsidian/com.jkrumm.obsidian-autostart.plist.template for why `open -a`
# and no KeepAlive.
#
# Dev-host gated on the `cache` backend marker, the same signal
# caddy-dns-build uses — the MacBook opens Obsidian when a human wants it.
#
# The WHOLE recipe is one continued shell line, deliberately. `exit 0` in a make
# recipe ends only that line's shell and make happily runs the next one, so a
# gate written as its own line does not gate anything.
.PHONY: obsidian-autostart obsidian-autostart-teardown
obsidian-autostart:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — obsidian-autostart skipped"; \
	elif [ ! -d "/Applications/Obsidian.app" ]; then \
		echo "  ✗ Obsidian not installed at /Applications/Obsidian.app"; exit 1; \
	else \
		mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs" || exit 1; \
		$(MAKE) --no-print-directory _render-plists \
			PLISTS="com.jkrumm.obsidian-autostart" PLIST_DIR="$(DOTFILES_DIR)/obsidian" || exit 1; \
		if pgrep -x Obsidian >/dev/null 2>&1; then \
			echo "    ✓ Obsidian running (pid $$(pgrep -x Obsidian | head -1)) — will also start at next login"; \
		else \
			echo "    ! Obsidian not running right now — 'open -a Obsidian' or reboot to verify"; \
		fi; \
		if [ -x /usr/local/bin/obsidian ]; then \
			echo "    · obsidian-cli present (/usr/local/bin/obsidian) — the /brain agent door"; \
		else \
			echo "    ! obsidian-cli missing — /brain falls back to filesystem access"; \
		fi; \
	fi
obsidian-autostart-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.obsidian-autostart.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST"; \
	echo "  ✓ obsidian-autostart torn down (unloaded + plist removed; the app is left running)"

.PHONY: herdr-app-setup
herdr-app-setup:
	@bash $(DOTFILES_DIR)/scripts/herdr-app-setup.sh

.PHONY: claude-account-sync-test
claude-account-sync-test: ## Hermetic test for claude-account-sync.sh (stub hc, temp dirs)
	@bash $(DOTFILES_DIR)/scripts/claude-account-sync.test.sh

.PHONY: herdr-glance-sync-test
herdr-glance-sync-test: ## Hermetic test for herdr-glance-sync.sh (stub hc and herdr-app, temp dirs)
	@bash $(DOTFILES_DIR)/scripts/herdr-glance-sync.test.sh

.PHONY: herdr-app-keys-test
herdr-app-keys-test: ## Hermetic test for herdr-app-keys.sh (jq merge into a temp keys.json)
	@bash $(DOTFILES_DIR)/scripts/herdr-app-keys.test.sh

# kiri trial (docs/kiri-trial.md). Colima and the default docker context are never touched:
# every docker command here names --context kiri. `kiri setup` is never run.
.PHONY: kiri-sample-on kiri-sample-off kiri-install kiri-up kiri-down kiri-status kiri-teardown kiri-docker kiri-compose kiri-trial
kiri-install: ## Install the pinned kiri release (sha256, signature, team, notarization checked); no sudo
	@$(KIRI_ENV) bash $(DOTFILES_DIR)/kiri/kiri-setup.sh install

kiri-up: ## Create the kiri docker context, bootstrap com.jkrumm.kiri, wait for the socket
	@$(KIRI_ENV) bash $(DOTFILES_DIR)/kiri/kiri-setup.sh up

kiri-down: ## Boot com.jkrumm.kiri out (daemon and VM stop; files stay)
	@$(KIRI_ENV) bash $(DOTFILES_DIR)/kiri/kiri-setup.sh down

kiri-sample-on: ## Start the 15-minute footprint/health sampler of the trial's 48-hour reading
	@$(KIRI_ENV) bash $(DOTFILES_DIR)/kiri/kiri-setup.sh sample-on

kiri-sample-off: ## Stop the sampler
	@$(KIRI_ENV) bash $(DOTFILES_DIR)/kiri/kiri-setup.sh sample-off

kiri-status: ## Agent, daemon, socket, installed versions (read-only)
	@$(KIRI_ENV) bash $(DOTFILES_DIR)/kiri/kiri-setup.sh status

kiri-teardown: ## Remove the kiri install, context, plist and ~/.kiri
	@$(KIRI_ENV) bash $(DOTFILES_DIR)/kiri/kiri-setup.sh teardown

kiri-docker: ## docker --context kiri $(ARGS)
	@docker --context kiri $(ARGS)

kiri-compose: ## docker --context kiri compose $(ARGS)
	@docker --context kiri compose $(ARGS)

.PHONY: container-install container-measure container-stop container-teardown
container-install: ## Expand Apple's signed container pkg under ~/.local/share/apple-container (checked, never installed)
	@$(CONTAINER_ENV) bash $(DOTFILES_DIR)/kiri/container-trial.sh install

container-measure: ## Start Apple's container service, take the seven readings of the trial, stop it (~15 min)
	@$(CONTAINER_ENV) bash $(DOTFILES_DIR)/kiri/container-trial.sh measure

container-stop: ## Stop Apple's container service and every container with it
	@$(CONTAINER_ENV) bash $(DOTFILES_DIR)/kiri/container-trial.sh stop

container-teardown: ## Stop it and remove the expanded install and its data
	@$(CONTAINER_ENV) bash $(DOTFILES_DIR)/kiri/container-trial.sh teardown

kiri-trial: ## One measurement of docs/kiri-trial.md: make kiri-trial STEP=a|b|c-mariadb|c-linewatch|c-internal|c-tun|c-restart|d|e|sample
	@bash $(DOTFILES_DIR)/kiri/kiri-trial.sh $(STEP) $(ARGS)

# The look: one command, both machines. Three programs paint one screen and none
# of them can see the other two — the terminal paints pane content from its ANSI
# palette, the Herdr app paints its own chrome, starship paints the prompt inside that.
# Applying the theme therefore means touching all three, and forgetting one is
# how they drift apart. `make theme` is the canonical verb for that; it is a
# subset of `make setup` and safe to run repeatedly on either machine.
#
# Deliberately NOT split into apply/reload variants — a theme change you cannot
# see is indistinguishable from one that did not apply, so the reload is part of
# applying it. Terminates: no watchers, no tailing.
.PHONY: theme
theme:
	@echo ""
	@echo "  Applying One Zinc (terminal)"
	@echo ""
	@$(MAKE) --no-print-directory _setup-ghostty
	@$(MAKE) --no-print-directory _link \
		SRC="$(DOTFILES_DIR)/config/starship.toml" \
		DST="$(HOME)/.config/starship.toml"
	@# Assert rather than trust: ghostty validates its own config, but it does
	@# NOT validate theme VALUES — a bad hex silently falls back to defaults. So
	@# check the files the config actually names are present and non-empty.
	@for t in one-zinc-dark one-zinc-light; do \
		f="$(HOME)/.config/ghostty/themes/$$t"; \
		[ -s "$$f" ] || { echo "  ✗ theme $$t missing or empty at $$f"; exit 1; }; \
	done
	@# Resolve a ghostty binary rather than trusting PATH. The ghostty CASK ships
	@# no binary (app bundle + manpages + completions only), so `which ghostty`
	@# resolves nothing on a fresh machine. Prefer the standalone app, fall back
	@# to PATH (e.g. a Homebrew formula install of ghostty).
	@GB="/Applications/Ghostty.app/Contents/MacOS/ghostty"; \
	[ -x "$$GB" ] || GB="$$(command -v ghostty 2>/dev/null)"; \
	if [ -n "$$GB" ] && [ -x "$$GB" ]; then \
		"$$GB" +validate-config --config-file="$(HOME)/.config/ghostty/config" >/dev/null || exit 1; \
		echo "    ✓ ghostty config valid ($$GB)"; \
	else \
		echo "    · no ghostty binary found — config not validated"; \
	fi
	@echo ""
	@echo "  Done. Reload Ghostty to pick up the terminal palette."
	@echo ""

# Remote-dev readiness heartbeat (herdr-core + sshd + tailscaled) pushed to
# Uptime Kuma every 5 minutes. Opt-in per machine like `remote-access` — this
# belongs on the dev host (the mini), not on a laptop that is meant to be
# closed half the day and would just page about itself.
DEVHOST_PUSH_URL_FILE ?= $(HOME)/.config/uptime-kuma/devhost-push-url
.PHONY: devhost-health-setup devhost-health-teardown devhost-health-check
devhost-health-setup:
	@# Assert the push URL exists rather than installing an agent that can only
	@# fail: the Kuma monitor has to exist first so it can hand out a push token.
	@if [ ! -r "$(DEVHOST_PUSH_URL_FILE)" ]; then \
		echo "  ✗ no push URL at $(DEVHOST_PUSH_URL_FILE)"; \
		echo "    1. Declare the monitor in homelab/uptime-kuma/monitors.yaml"; \
		echo "       (group 'Local', interval 600, retry_interval 600, maxretries 1), then from"; \
		echo "       ~/SourceRoot/homelab run: make uk-sync"; \
		echo "       600s must exceed the agent's 300s cadence so one skipped"; \
		echo "       run does not page; time-to-DOWN is about 20 min."; \
		echo "    2. mkdir -p $(dir $(DEVHOST_PUSH_URL_FILE))"; \
		echo "    3. Read the monitor's pushToken back off the Kuma API and write"; \
		echo "       <base>/api/push/<token> to $(DEVHOST_PUSH_URL_FILE), chmod 600."; \
		echo "       Print the token alone — 'op run' masks secret values in its"; \
		echo "       own stdout, so a full URL comes back partly concealed."; \
		echo "    4. Re-run: make devhost-health-setup"; \
		exit 1; \
	fi
	@# Secure the token or refuse. Ignoring a failed chmod would let the agent go
	@# live with a group/world-readable push URL — anyone local could then forge
	@# healthy heartbeats and mask a real outage, which is worse than no monitor.
	@if [ ! -f "$(DEVHOST_PUSH_URL_FILE)" ]; then \
		echo "  ✗ $(DEVHOST_PUSH_URL_FILE) is not a regular file — refusing"; exit 1; \
	fi
	@chmod 600 "$(DEVHOST_PUSH_URL_FILE)" || { \
		echo "  ✗ cannot chmod 600 $(DEVHOST_PUSH_URL_FILE) — refusing to install a forgeable heartbeat"; exit 1; }
	@PERMS=$$(stat -f '%Lp' "$(DEVHOST_PUSH_URL_FILE)"); \
	if [ "$$PERMS" != "600" ]; then \
		echo "  ✗ $(DEVHOST_PUSH_URL_FILE) is mode $$PERMS, expected 600 — refusing"; exit 1; \
	fi
	@mkdir -p "$(LAUNCHAGENTS)"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.devhost-health" PLIST_DIR="$(DOTFILES_DIR)/scripts"
	@echo "    ↳ every 5 min → push herdr-core/sshd/tailscale readiness to Uptime Kuma"
devhost-health-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.devhost-health.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.devhost-health.json"; \
	echo "  ✓ devhost-health torn down (unloaded, plist and jobrun state removed)"
devhost-health-check:
	@bash $(DOTFILES_DIR)/scripts/devhost-health-check.sh

# human-queue — the async present-human channel from the mini. An agent there
# enqueues with `ask-human.sh`; these two targets are the MacBook-side drain,
# run by a human, never by a poller (see scripts/human-queue.sh's header for
# why: the ssh hop rides the per-use biometric 1Password SSH agent, and a
# LaunchAgent draining it would fire Touch ID on its own schedule). No setup/
# teardown pair here on purpose — there is nothing to install.
#
# `human-queue` WALKS the queue rather than just printing it — listing and then
# making the human retype an id was friction with no security value: the gate
# that matters (a TTY, a typed 'yes', the unmodified proposed string) lives in
# human-queue.sh's run_one and is identical either way. Without a TTY it
# degrades to a list, which is what human-queue-count's hook path relies on.
.PHONY: human-queue human-queue-count human-queue-list human-queue-show human-queue-run human-queue-resolve human-queue-deny
human-queue:
	@bash $(DOTFILES_DIR)/scripts/human-queue.sh drain
human-queue-list:
	@bash $(DOTFILES_DIR)/scripts/human-queue.sh list
human-queue-count:
	@bash $(DOTFILES_DIR)/scripts/human-queue.sh count
human-queue-show:
	@test -n "$(ID)" || { echo "usage: make human-queue-show ID=<request-id>"; exit 1; }
	@bash $(DOTFILES_DIR)/scripts/human-queue.sh show "$(ID)"
human-queue-run:
	@test -n "$(ID)" || { echo "usage: make human-queue-run ID=<request-id>"; exit 1; }
	@bash $(DOTFILES_DIR)/scripts/human-queue.sh run "$(ID)"
human-queue-resolve:
	@test -n "$(ID)" || { echo "usage: make human-queue-resolve ID=<request-id> [NOTE=...]"; exit 1; }
	@bash $(DOTFILES_DIR)/scripts/human-queue.sh resolve "$(ID)" $(NOTE)
human-queue-deny:
	@test -n "$(ID)" || { echo "usage: make human-queue-deny ID=<request-id> [REASON=...]"; exit 1; }
	@bash $(DOTFILES_DIR)/scripts/human-queue.sh deny "$(ID)" $(REASON)

# ----------------------------------------------------------------------------
# Drift check (dev host only)
#
# Reports what has fallen behind upstream — the
# xcaddy/caddy-dns modules built into caddy, brew-upgrade recency, pending macOS
# updates. It NEVER upgrades anything; the full argument for that restraint is
# scripts/drift-check.sh's header, and it is the same one that keeps the runaway
# reaper report-only.
#
# No scheduler of its own any more (the com.jkrumm.drift-check agent was retired
# 2026-11-06): once a day the 300s devhost-health heartbeat runs scripts/drift-check.sh
# as a bounded side job after its composite push (20 h stamp, 60 s timeout, skipped when
# the heartbeat is already late; see devhost-health-check.sh). That is safe now because
# every heartbeat run is bounded, so drift's network calls cannot freeze the pusher, and
# drift-check.sh degrades a network failure to "skipped", never to a page. It still pushes
# to its own monitor, MacMini Drift - Push. `drift-check-setup` below is the one-time
# migration (boots the old agent out on deploy) plus the brew-upgrade stamp seed.
# ----------------------------------------------------------------------------
DRIFT_PUSH_URL_FILE ?= $(HOME)/.config/uptime-kuma/drift-push-url
.PHONY: drift-check-setup drift-check-teardown drift-findings

# The factory's weekly hygiene probe (project.yaml hygiene.probes, name mini-drift): one FACTORY-FINDING line per aged
# brew-upgrade drift, nothing for the classes a person applies. Exits 0 whenever the drift state was read.
drift-findings:
	@/bin/bash $(DOTFILES_DIR)/scripts/drift-check.sh --findings

# ----------------------------------------------------------------------------
# The applier for the one drift item drift-check cannot clear on its own. Paired
# with it: notice unattended, apply attended — this
# needs a TTY (or YES=1), reboots the dev host, and asserts the version actually
# moved. The procedure is not obvious: `softwareupdate -R` prints "Restarting..."
# and returns without restarting, and forcing a reboot there boots the OLD OS
# with every artifact still looking armed. See the script header.
# ----------------------------------------------------------------------------
.PHONY: mini-macos-update
mini-macos-update:
	@bash $(DOTFILES_DIR)/scripts/mini-macos-update.sh

# The restart as a procedure, not a command: drains the factory queue, tells the leads, waits for merge windows
# and deploys to end, runs mini-macos-update, waits for `make recovery-check` to read 0 waiting, sets the queue
# back to run. TTY or YES=1; DRY_RUN=1 prints each step and runs nothing. From the MacBook; REASON=maintenance also on the
# mini itself, where com.jkrumm.restart-resume (below) does the recovery wait after the boot. docs/recovery-drill.md §4.
.PHONY: planned-restart planned-restart-test
planned-restart:
	@bash $(DOTFILES_DIR)/scripts/planned-restart.sh

planned-restart-test:
	@shellcheck -S warning $(DOTFILES_DIR)/scripts/planned-restart.sh $(DOTFILES_DIR)/scripts/mini-reboot.sh $(DOTFILES_DIR)/scripts/lib/resume-snapshot.sh $(DOTFILES_DIR)/scripts/lib/restart-marker.sh $(DOTFILES_DIR)/scripts/lib/local-sh.sh $(DOTFILES_DIR)/scripts/lib/update-prepare.sh $(DOTFILES_DIR)/scripts/restart-resume.sh $(DOTFILES_DIR)/scripts/planned-restart.test.sh
	@/bin/bash $(DOTFILES_DIR)/scripts/planned-restart.test.sh

# The after-boot half of a planned restart started on the mini: at login and every 15 min, a no-op without the
# restart's marker. Dev host only. Teardown removes the jobrun state file too.
.PHONY: restart-resume-setup restart-resume-teardown
restart-resume-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — restart-resume skipped"; exit 0; fi; \
	chmod +x "$(DOTFILES_DIR)/scripts/restart-resume.sh"; \
	mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
	$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.restart-resume" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
	echo "    ↳ at login and every 15 min; log: ~/Library/Logs/restart-resume.log"
restart-resume-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.restart-resume.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.restart-resume.json"; \
	echo "  ✓ restart-resume torn down (unloaded, plist and jobrun state removed)"

# The monitor is OPTIONAL here, unlike devhost-health-setup which refuses
# without one. Drift is a report a human reads; the agent is useful on a
# machine with no Kuma wiring at all, and drift-check.sh skips the push
# silently when the URL file is absent (same contract as secrets).
# Seed the brew-upgrade stamp to NOW rather than leaving it absent. Without
# this, installing the agent immediately starts a 30-day clock from "never
# run" on a machine that has in fact run it — and a monitor whose first act
# is to report a fault it invented is one you learn to disbelieve. Same
# reasoning as opbackup-setup backdating its stamp off the newest remote
# backup. Only ever seeds; an existing stamp is left alone.
drift-check-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — drift-check-setup skipped"; \
		exit 0; \
	fi; \
	if [ -f "$(DRIFT_PUSH_URL_FILE)" ]; then \
		chmod 600 "$(DRIFT_PUSH_URL_FILE)" || { \
			echo "  ✗ cannot chmod 600 $(DRIFT_PUSH_URL_FILE) — refusing to install a forgeable heartbeat"; exit 1; }; \
		echo "    ✓ push URL present (monitor: MacMini Drift - Push)"; \
	else \
		echo "    · no push URL at $(DRIFT_PUSH_URL_FILE) — installing report-only"; \
		echo "      to wire the monitor: declare it in homelab/uptime-kuma/monitors.yaml"; \
		echo "      (group 'Local', interval 172800, maxretries 0 — 2d must exceed the"; \
		echo "      agent's daily cadence), make uk-sync, then write <base>/api/push/<token>"; \
		echo "      to that path, chmod 600."; \
	fi; \
	STAMP="$(HOME)/.local/state/brew-upgrade/last-success"; \
	if [ ! -f "$$STAMP" ]; then \
		mkdir -p "$$(dirname "$$STAMP")" || exit 1; \
		: > "$$STAMP" || exit 1; \
		echo "    ✓ brew-upgrade stamp seeded (clock starts now, not at 'never')"; \
	fi; \
	$(MAKE) --no-print-directory drift-check-teardown || exit 1; \
	echo "    ↳ drift now rides the devhost-health heartbeat once a day (bounded, reports only, never upgrades)"

# Removes the retired com.jkrumm.drift-check agent: unload + plist + jobrun state. Idempotent.
drift-check-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.drift-check.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST" "$(JOBRUN_STATE_DIR)/com.jkrumm.drift-check.json" || exit 1; \
	echo "    ✓ retired drift-check agent removed (unloaded, plist and jobrun state)"

# ----------------------------------------------------------------------------
# host-agent (both machines)
#
# A slim OpenTelemetry Collector built with ocb from agent/manifest.yaml (a copy of vps/agent/manifest.yaml):
# host metrics every 30/60 s plus an OTLP receiver on 127.0.0.1:4416 (gRPC) / :4417 (HTTP), exported to the authed
# ClickStack endpoint with a disk-backed queue. host.name is mini or macbook, from the machine's secrets backend.
# The binary is built, not downloaded (scripts/host-agent-install.sh), and rebuilt only when a pin or the manifest
# changes. The heartbeat keeps running beside it (docs/host-agent.md).
# ----------------------------------------------------------------------------
HOST_AGENT_VERSION ?= 0.165.0
OCB_VERSION        ?= 0.165.0
HOST_AGENT_ENV     := $(HOME)/.config/host-agent/agent.env

.PHONY: agent-setup agent-status agent-uninstall
# agent-reload is agent-setup without the secrets read: what the MacBook's dotfiles-sync runs after a pull.
.PHONY: agent-reload
agent-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" = "op" ]; then \
		echo "    → reading the ClickStack endpoint and key into $(HOST_AGENT_ENV) (mode 600; a LaunchAgent cannot answer 1Password's prompt; a rotated key is picked up by re-running this)"; \
		mkdir -p "$(dir $(HOST_AGENT_ENV))"; \
		( umask 077; \
		  E=$$(secrets-run read op://mini/agent-workflows/OTEL_EXPORTER_OTLP_ENDPOINT) && K=$$(secrets-run read op://vps/argo/HYPERDX_API_KEY_PROD) \
		  && printf 'AGENT_OTLP_ENDPOINT=%s\nAGENT_OTLP_API_KEY=%s\n' "$$E" "$$K" > "$(HOST_AGENT_ENV).new" \
		  && mv "$(HOST_AGENT_ENV).new" "$(HOST_AGENT_ENV)" ) \
		|| { rm -f "$(HOST_AGENT_ENV).new"; echo "  ✗ could not read the two refs through secrets-run"; exit 1; }; \
	elif [ "$$BACKEND" != "cache" ]; then \
		echo "  ✗ unknown secrets backend '$$BACKEND'"; exit 1; \
	fi
	@$(MAKE) --no-print-directory agent-reload
	@$(MAKE) --no-print-directory agent-status

agent-reload:
	@if [ "$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null)" = "op" ] && [ ! -f "$(HOST_AGENT_ENV)" ]; then \
		echo "    · host-agent is not set up here — run make agent-setup once (it needs 1Password)"; exit 0; \
	fi; \
	$(MAKE) --no-print-directory _agent-converge

.PHONY: _agent-converge
_agent-converge:
	@HOST_AGENT_VERSION="$(HOST_AGENT_VERSION)" OCB_VERSION="$(OCB_VERSION)" bash $(DOTFILES_DIR)/scripts/host-agent-install.sh
	@if [ -f "$(HOST_AGENT_ENV)" ] && [ "$$(stat -f '%Lp' "$(HOST_AGENT_ENV)")" != "600" ]; then \
		echo "  ✗ $(HOST_AGENT_ENV) is not mode 600 — refusing to run with a readable credential file"; exit 1; \
	fi
	@command -v mactop >/dev/null 2>&1 || { echo "  ✗ mactop not found — brew install mactop"; exit 1; }
	@mkdir -p "$(HOME)/.local/state/host-agent" "$(LAUNCHAGENTS)"
	@$(MAKE) --no-print-directory _render-plists PLISTS="com.jkrumm.mactop com.jkrumm.host-agent" PLIST_DIR="$(DOTFILES_DIR)/agent"
	@for f in "$(HOST_AGENT_ENV)" "$(DOTFILES_DIR)/agent/host-agent-wrapper.sh"; do [ ! -f "$$f" ] || set -- "$$@" "$$f"; done; \
	bash "$(DOTFILES_DIR)/scripts/agent-refresh.sh" com.jkrumm.host-agent "$$@" \
		"$(DOTFILES_DIR)/agent/config.yaml" "$(DOTFILES_DIR)/agent/config.mini.yaml"
	@for label in com.jkrumm.mactop com.jkrumm.host-agent; do \
		if $(LAUNCHD_OFF) "$$label"; then continue; fi; \
		if launchctl list 2>/dev/null | awk -v l="$$label" '$$3==l{f=1} END{exit !f}'; then \
			echo "    ✓ $$label loaded"; \
		else \
			echo "  ✗ $$label not loaded — check ~/Library/Logs/$${label#com.jkrumm.}.err"; exit 1; \
		fi; \
	done

# Read-only: the doctor's host-agent section.
agent-status:
	@DOCTOR_SECTIONS=host_agent bash $(DOTFILES_DIR)/scripts/doctor.sh --local

agent-uninstall:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.host-agent.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST"; \
	MPLIST="$(LAUNCHAGENTS)/com.jkrumm.mactop.plist"; \
	launchctl unload "$$MPLIST" 2>/dev/null || true; \
	rm -f "$$MPLIST"; \
	echo "  ✓ host-agent and mactop unloaded + plists removed"; \
	echo "    · binary, queue and env file left untouched (~/.local/bin/host-agent, ~/.local/state/host-agent, $(HOST_AGENT_ENV))"

# ----------------------------------------------------------------------------
# Lock at boot (dev host only)
#
# Automatic login is what lets the mini reboot itself after a
# power cut with the login keychain unlocked (Claude Code's Max credential lives
# there and is only reachable from a GUI-session process). The cost is that a
# fresh boot lands on an unlocked desktop. This agent locks it immediately.
#
# Two halves, and the agent alone is useless: `sysadminctl -screenLock immediate`
# removes the grace period, the agent fires the screen-off. The setup target
# refuses to install unless the first half is already in place, because a plist
# that silently sleeps the display and leaves the machine unlocked is worse than
# no plist — it reads as done.
#
# Scope: this stops someone walking up and using the desktop, nothing more
# (docs/remote-dev.md).
# ----------------------------------------------------------------------------
.PHONY: lock-at-boot-setup lock-at-boot-teardown lock-at-boot-check
lock-at-boot-setup:
	@BACKEND=$$(tr -d '[:space:]' < "$(HOME)/.config/secrets/backend" 2>/dev/null || echo ""); \
	if [ "$$BACKEND" != "cache" ]; then \
		echo "    · not the dev host (backend=$${BACKEND:-unset}) — lock-at-boot skipped"; \
	elif ! sysadminctl -autologin status 2>&1 | grep -q 'Automatic login user'; then \
		echo "    · automatic login is off — nothing to lock at boot, skipped"; \
	else \
		LOCK=$$(sysadminctl -screenLock status 2>&1 | sed 's/.*] //'); \
		case "$$LOCK" in \
		  *immediate*|*"delay is 0 "*) ;; \
		  *) echo "  ✗ screen lock is not immediate — refusing to install"; \
		     echo "      $$LOCK"; \
		     echo "    The agent only sleeps the display; the lock comes from this"; \
		     echo "    setting. Without it the machine still boots into an unlocked"; \
		     echo "    desktop for the configured delay, while looking configured."; \
		     echo "    Fix it, then re-run this target."; \
		     echo ""; \
		     echo "    PREFERRED — no password on any command line:"; \
		     echo "      System Settings > Lock Screen > require password after"; \
		     echo "      screensaver/display off -> Immediately"; \
		     echo "      (Systemeinstellungen > Sperrbildschirm -> 'Sofort')"; \
		     echo ""; \
		     echo "    CLI form, if you prefer it. NOTE sysadminctl does NOT prompt —"; \
		     echo "    unlike -autologin it has no interactive form, so the password"; \
		     echo "    must be inline. histignorespace is OFF on this machine, so a"; \
		     echo "    leading space does NOT keep it out of ~/.zsh_history — enable"; \
		     echo "    it for the current shell first:"; \
		     echo "      setopt histignorespace"; \
		     echo "       sysadminctl -screenLock immediate -password 'YOUR-PASSWORD'"; \
		     echo ""; \
		     echo "    Then: make lock-at-boot-setup"; \
		     exit 1;; \
		esac; \
		mkdir -p "$(LAUNCHAGENTS)" "$(HOME)/Library/Logs"; \
		$(MAKE) --no-print-directory _render-plists \
			PLISTS="com.jkrumm.lock-at-boot" PLIST_DIR="$(DOTFILES_DIR)/scripts" || exit 1; \
		echo "    ↳ auto-login lands on a lock screen; session + keychain stay up"; \
	fi
lock-at-boot-teardown:
	@PLIST="$(LAUNCHAGENTS)/com.jkrumm.lock-at-boot.plist"; \
	launchctl unload "$$PLIST" 2>/dev/null || true; \
	rm -f "$$PLIST"; \
	echo "  ✓ lock-at-boot torn down (screenLock setting left alone — it is not this target's state)"
lock-at-boot-check:
	@echo "  filevault  : $$(fdesetup status 2>&1)"
	@echo "  autologin  : $$(sysadminctl -autologin status 2>&1 | sed 's/.*] //')"
	@echo "  autorestart: $$(pmset -g custom 2>/dev/null | awk '/^ *autorestart /{print $$2}' | head -1) (1 = powers itself on after a power cut)"
	@echo "  screenLock : $$(sysadminctl -screenLock status 2>&1 | sed 's/.*] //')"
	@if [ -f "$(LAUNCHAGENTS)/com.jkrumm.lock-at-boot.plist" ]; then \
		echo "  agent      : installed"; \
	else \
		echo "  agent      : NOT installed"; \
	fi
	@if ioreg -n Root -d1 -a 2>/dev/null | grep -q CGSSessionScreenIsLocked; then \
		echo "  screen     : LOCKED"; \
	else \
		echo "  screen     : unlocked"; \
	fi
	@echo "  keychain   : $$(security show-keychain-info "$(HOME)/Library/Keychains/login.keychain-db" 2>&1 | sed 's/.*db" //')"
	@echo "  last run   : $$(tail -1 "$(HOME)/Library/Logs/lock-at-boot.log" 2>/dev/null || echo '(no log yet — has not booted since install)')"

# ============================================================================
# Help
# ============================================================================

.PHONY: help
help:
	@echo ""
	@echo "  dotfiles"
	@echo ""
	@echo "  make setup              Idempotent full setup — symlinks, secrets, settings, browser"
	@echo "  make clean              Purge brew/npm/pnpm/bun caches"
	@echo "  make status             Verify symlink health + Keychain secrets"
	@echo "  make check              All local validation (architecture map, secrets lint, hook tests)"
	@echo "  make check-run-test     Hermetic suite for the runner behind make check (scripts/check-run.sh)"
	@echo "  make deploy             Converge this machine (wraps setup)"
	@echo "  make verify             Probe the live system (= doctor)"
	@echo "  make logs               Bounded tail of the dotfiles-owned agent logs"
	@echo "  make github-config      Apply branch protection, merge + security settings to all repos"
	@echo "  make github-config-tighten  Same, writing only what tightens protection (a factory session's mode)"
	@echo "  make github-config-dry  Preview without applying"
	@echo ""
	@echo "  make brew-check         Verify the machine matches the Brewfile (read-only)"
	@echo "  make brew-diff          List installed packages not declared in the Brewfile (dry-run)"
	@echo "  make brew-upgrade       Upgrade outdated homebrew/core formulae (skips pinned caddy + casks + third-party taps, then asserts the invariants)"
	@echo "  make brew-upgrade-dry   Preview without upgrading"
	@echo "  make bun-upgrade        Move the system Bun (oven-sh/bun only, cleanup off, no restart); lists processes on the old path"
	@echo "  make bun-cleanup        After the proofs: drop ~/.bun/bin/bun and the old Cellar path (refuses while any still runs)"
	@echo "  make brew-upgrade-container  Deliberate container upgrade: stops container services, needs a click at the mini's screen"
	@echo "  make update-inventory   Read-only: what is pending on this Mac (and the mini from the MacBook) — brew, casks with cooldown, Claude Code, herdr, factory"
	@echo "  make architecture-check Assert every loaded/on-disk launchd label is in docs/architecture.md, and every mapped label for this machine exists"
	@echo "  make architecture-check-test Hermetic suite for the above (fake launchctl + map)"
	@echo "  make cli-refs           quoted CLI commands/flags in agent texts the live CLI lacks, CLI index rows, injected commands (ARGS=\"--root <dir> --json\")"
	@echo "  make paper-link-test    Hermetic suite for scripts/paper-link.sh (argo checkout, link, mini no-op, MacBook host config, old print link retired)"
	@echo "  make paper-link         Put paper on PATH from the argo checkout (MacBook; on the mini Argo's deploy links it)"
	@echo "  make jobs-test          bun test jobrun + jobs-grade + the canary"
	@echo "  make log-rotate-test    Hermetic suite for log-rotate.sh (list derived from plists)"
	@echo "  make disk-sweep-test    Hermetic suite for disk-sweep.sh (every step that needs no live host)"
	@echo "  make storage-yaml-test  Parse docs/storage.yaml (the storage map): disks, classes, copies, no host name"
	@echo "  make agent-history-setup        Load the 07:30 job that packs agent transcripts to the HomeLab (mini; -run, -teardown)"
	@echo "  make disk-budget-test   Lint config/mini/disk-budget.yaml (caps under the commit limit, docs/disk.md in sync) + the check's suite"
	@echo "  make volume-gate-test   Hermetic suite for the external volume gate, unlock job and check"
	@echo "  make cargo-target-seed-test Hermetic suite for cargo-target-seed (the touch rule, key, clone, build, prune)"
	@echo "  make opencode-guard-probe  Run the OpenCode build (ARGS=\"--bin <build>\") against claude-guards: a known command must be denied"
	@echo "  make smb-keepalive-test Hermetic suite for smb/smb-keepalive.sh (hung-stat remount path)"
	@echo "  make jobrun-canary-setup     Dev-host only: load the 300s canary job (exits 1 unless config/jobrun-canary.json is healthy)"
	@echo "  make basalt-reference-setup  Dev-host only: install basalt-reference's env.tpl and plist, not loaded (the basalt-server deploy loads it)"
	@echo "  make mail-core-setup         Dev-host only: install mail-core's env.tpl and plist, not loaded (the argo deploy loads it)"
	@echo "  make finances-setup          Dev-host only, once at the argo cutover: install and LOAD the four finances LaunchAgents"
	@echo "  make argo-cli-setup          Dev-host only: write ~/.config/argo/cli.env.tpl, the token refs the argo CLI falls back to"
	@echo "  make argo-door-setup         Dev-host only: keep the gateway door-token file's argo line equal to op://mini/argo/GATEWAY_DOOR_TOKEN"
	@echo "  make hooks-test         bun test hooks/ — run after any hook edit"
	@echo "  make worktree-audit     List stale git worktrees across SourceRoot + IuRoot (read-only)"
	@echo "  make worktree-prune     Remove the ones that are clean and fully merged into origin's default branch"
	@echo "  make secrets-lint       shellcheck secrets-run + the seed/rotate scripts"
	@echo "  make secrets-test       secrets-run regression suite (+ lint)"
	@echo "  make opbackup-seed-test Hermetic reseed-guard regression suite"
	@echo "  make brew-service-test  scripts/lib/brew-service.sh resolver suite"
	@echo "  make human-queue-test   Hermetic gui-run + validate_id regression suite"
	@echo "  make rd-test            rd work / say / issue host-script + factory-hook suites"
	@echo "  make launchd-restarts-test Hermetic restart-classification + marker suite"
	@echo "  make agent-refresh-test    Hermetic suite for the restart-if-program-changed helper"
	@echo "  make caddy-registry-test   Hermetic Caddyfile registry suite (port rows, path restrictions, refusals)"
	@echo "  make caddy-tailnet-test    Hermetic tailnet generator suite (extra FQDN doors, refusals, missing file)"
	@echo "  make swapout-rate-test  Hermetic swapout-rate delta/reset suite"
	@echo "  make devhost-heartbeat-test  Hermetic heartbeat bounded-run / budget / side-monitor suite"
	@echo "  make recovery-check  Read-only after a boot: resumable vs running-claude terminals (ARGS=--json)"
	@echo ""
	@echo "  make colima-start    Start the Docker VM (mini: by hand only; MacBook: the brew service)"
	@echo "  make colima-stop     Stop the Docker VM"
	@echo "  make kiri-install|kiri-up|kiri-down|kiri-status|kiri-teardown   The kiri trial (docs/kiri-trial.md): pinned install, daemon, remove; kiri-sample-on|off = the 48-hour sampler"
	@echo "  make kiri-docker|kiri-compose ARGS=...   docker --context kiri ...;  make kiri-trial STEP=a|b|c-*|d|e|sample   one measurement"
	@echo "  make container-install|container-measure|container-stop|container-teardown   Apple's container, the trial's second candidate (expanded, never installed)"
	@echo "  make colima-restart  Apply COLIMA_CPU/MEMORY, restart the VM"
	@echo "  make colima-status   Show VM status"
	@echo "  make pg-plan         What pg-apply would change on the one Postgres (PG_ARGS passes flags)"
	@echo "  make pg-apply        Converge the one Postgres onto config/postgres/cluster.yaml"
	@echo "  make pg-top-statements  The three slowest statements per database over the last week"
	@echo "  make pg-process-type Pin ProcessType Interactive in Postgres's brew plist (file only; the reload is docs/postgres.md)"
	@echo "  make pg-fresh-build  Prove the declaration: scratch cluster + restore of every database equals live"
	@echo "  make pg-rollback-drill  Cutover's switch with an injected failure (detached, drains the queue)"
	@echo "  make pg-cutover      The move onto the one Postgres (detached, rolls back on any failure)"
	@echo "  make orbstack-remove Uninstall OrbStack after migrating to Colima (guarded; FORCE=1 to override)"
	@echo ""
	@echo "  make tinycast-check   Diff Tinycast's live settings against config/tinycast/ (-export adopts live, -apply adopts repo)"
	@echo "  make batt-setup       MacBook-only: start the charge-limiter daemon + cap at 80% (LIMIT=N)"
	@echo "  make batt-limit       Change the cap, e.g. make batt-limit LIMIT=100 (full charge before travel)"
	@echo "                        Add DAYS=N to also pause the daily 80% auto-reset for N days"
	@echo "  make batt-status      Show the battery charge-limiter status"
	@echo "  make libreget-settings  MacBook-only: merge the LibreGet download settings from dotfiles-private (quits and relaunches the app)"
	@echo "  make runner-mode-setup        MacBook-only: runner mode (stay awake, offer factory step slots)"
	@echo "  make runner-mode-teardown     MacBook-only: unload runner mode and stop its steps VM"
	@echo "  make runner-mode-test         Hermetic suite for scripts/runner-mode.sh"
	@echo "  make basalt-lab-setup         MacBook only: install Basalt Lab builds from the inbox"
	@echo "  make basalt-lab-teardown      MacBook only: unload the Basalt Lab installer"
	@echo "  make basalt-lab-install-test  Hermetic suite for scripts/basalt-lab-install.sh"
	@echo ""
	@echo "  make brain-sync-setup         Load the 5-minute brain vault sync through GitHub (role auto-detected)"
	@echo "  make brain-sync-teardown      Unload + remove the brain-sync LaunchAgent"
	@echo "  make brain-backup-setup       Load the nightly (03:30) brain vault leftover-dirt sweep"
	@echo "  make brain-backup-teardown    Unload + remove the brain-backup LaunchAgent"
	@echo "  make brain-web-refresh-setup      Load the 5-minute brain-web content refresh (rebuilds dist/ when the vault's HEAD moves)"
	@echo "  make brain-web-refresh-teardown   Unload + remove the brain-web-refresh LaunchAgent"
	@echo ""
	@echo "  make secrets-seed           Seed the SOPS+age cache from 1Password (reads dotfiles-private/headless.refs)"
	@echo "  make secrets-seed-new       Incremental seal: read only the refs the cache lacks, keep every other value"
	@echo "  make secrets-reseal-request Mini: raise the ONE reseal request for the refs the cache lacks (once per set; secrets-reseal-status lists them)"
	@echo "  make secrets-backend-cache  One-time: mark this machine as the headless cache backend (mini only)"
	@echo "  make secrets-service-account MacBook: create the mini's 1Password service account for the ref list's vaults, then seal its token"
	@echo "  make secrets-rotate         Rotate a cached secret end to end (biometric; refuses on a detached mini)"
	@echo "  make secrets-freshness-check    Push the secrets-cache staleness monitor once (the 300 s heartbeat does it otherwise)"
	@echo "  make opbackup-setup             Auto-trigger the 1Password vault backup (MacBook; hourly, guarded)"
	@echo "  make opbackup-check             Run the guard once — prints which precondition stopped it (FORCE=1 to run)"
	@echo "  make opbackup-teardown          Remove the auto-trigger (stamps kept)"
	@echo ""
	@echo "  Remote dev"
	@echo "  make authorized-keys            Install trusted SSH keys only — no sudo, no sshd/sharing changes (safe on the IU MacBook)"
	@echo "  make authorized-keys-rollback   Restore the newest ~/.ssh/authorized_keys backup (keeps the replaced file as .pre-rollback)"
	@echo "  make remote-access              Dev-host only: sshd + Screen Sharing + authorized keys (needs sudo)"
	@echo "  make git-headless               Dev-host only: write ~/.gitconfig-headless (no 1Password signing)"
	@echo "  make tailnet-sshd-setup         MacBook: userland sshd on :2222 for the mini's reverse reach"
	@echo "  make tailnet-sshd-status        MacBook: is that sshd loaded and listening (read-only)"
	@echo "  make tailnet-sshd-teardown      MacBook: unload + remove it"
	@echo "  make db-tunnel-setup            MacBook: KeepAlive ssh -L forwards into the mini's databases (dbtunnel/tunnels.conf)"
	@echo "  make db-tunnel-status           MacBook: tunnel agent + listening ports (read-only)"
	@echo "  make db-tunnel-teardown         MacBook: unload + remove the tunnel agent"
	@echo "  make theme                      Apply the look (terminal + prompt) and reload live — run on BOTH machines"
	@echo "  make herdr-core-setup           Install the official Herdr Core.app; mini: bootstrap the starter LaunchAgent (both machines)"
	@echo "  make tcc-check                  flag LaunchAgent programs without a durable file-access grant (docs/tcc.md; in make doctor)"
	@echo "  make herdr-core-update          Official core updater (hc update) in a quiet window, then verify (mini: an agent may run it; MacBook: the owner)"
	@echo "  make herdr-app-setup            Herdr desktop app (core eval): jk layout, space folders, CPU/MEM bar, spaces"
	@echo "  make devhost-health-setup       Load the 5-min herdr-core/sshd/tailscale heartbeat → Uptime Kuma"
	@echo "  make devhost-health-check       Run the readiness check once on demand (for testing)"
	@echo "  make devhost-health-teardown    Unload + remove the heartbeat agent"
	@echo "  make human-queue                MacBook: walk the mini's pending present-human requests (run/deny each)"
	@echo "  make human-queue-list           MacBook: just list them, act on nothing"
	@echo "  make human-queue-show ID=<id>   MacBook: print one request verbatim"
	@echo "  make human-queue-run ID=<id>    MacBook: review + confirm + execute one request"
	@echo "  make human-queue-resolve ID=<id> [NOTE=...]  MacBook: mark done without running the cmd"
	@echo "  make human-queue-deny ID=<id> [REASON=...]  MacBook: deny one request"
	@echo "  make human-queue-count          MacBook: print just the pending count (fast; used by the SessionStart hook)"
	@echo "  ask-human.sh ask '…' --push     mini: trigger the approval itself — a native dialog on the MacBook, no make human-queue needed"
	@echo "  make log-rotate-setup           Load the 15-min copytruncate rotation for this repo's LaunchAgent logs"
	@echo "  make log-rotate-check           Run the rotation once on demand (for testing)"
	@echo "  make log-rotate-teardown        Unload + remove the rotation agent"
	@echo "  make disk-sweep-setup           Load the daily 04:40 disk sweep (docker, colima fstrim, tmp, abandoned bun extractions, package caches, Lima IPSWs, simulator runtimes, closed worktrees' build dirs, main checkouts' idle cargo incremental cache, cargo seeds, ~/cache scratch, sccache cap)"
	@echo "  make sccache-setup              Load sccache as one launchd service (Interactive, KeepAlive, 127.0.0.1:4226, 15 GiB cap); replaces a server a build started"
	@echo "  make disk-sweep-fstrim-setup    Load the 4-hourly sweep (bun-tmp, ktrace, node-cache, and fstrim of the Colima data disk)"
	@echo "  make claude-accounts-verify     Read-only proof every launcher/spawner lands on the intended Claude account"
	@echo "  make claude-accounts-stamp      Run verify and, with no FAIL, record the Claude Code version as verified"
	@echo "  make claude-accounts-e2e        Real per-account claude -p + ingest + break tests (a few Haiku tokens; ARGS=--subagent)"
	@echo "  make shared-chrome-status        The shared headless Chrome behind /browse: up/down, supervisor, contexts (shared-chrome-setup, shared-chrome-teardown)"
	@echo "  make browser-reap-setup         Load the 30-min reaper for orphaned Playwright/puppeteer Chrome trees (browser-reap-run ARGS=--dry-run, browser-reap-teardown)"
	@echo "  make host-waste-check          Host waste checks, one line each (orphaned sleeps, tailscaled CPU, Photos analysis, sshd, fsmonitor); photos-analysis-off keeps mediaanalysisd off"
	@echo "  make host-waste-test           Hermetic suite for host-waste-check.sh (ps, launchctl, tailscale stubs)"
	@echo "  make photos-analysis-off       Dev host: disable Photos analysis (mediaanalysisd, photoanalysisd); make setup runs it"
	@echo "  make host-cpu SECS=300         The host daemons' CPU in cores over a window (Photos analysis, Spotlight, XProtect, tailscaled, rclone, kernel_task)"
	@echo "  make host-churn MINUTES=60     System CPU share, fseventsd cores and the busiest processes from the recorder's rows; host-churn-setup installs it (docs/remote-dev.md File churn)"
	@echo "  make vps-steps-trim            Empty the VPS step bun cache if its disk is over 75 %; ARGS=--dry-run; vps-steps-trim-setup runs it hourly"
	@echo "  make steps-host-check          MacBook: Spotlight off for ~/.factory-steps, the steps VM's disk, the folder's size (read-only)"
	@echo "  make ext-mirror-setup           Load the 05:00 mirror of the HomeLab onto the external volume (mini; -run, -status, -test, -teardown)"
	@echo "  make hl-manifest-setup          Load the daily 05:30 HomeLab file manifest for hl find (mini; -run, -test, -teardown)"
	@echo "  make macwhisper-export-setup    Load the 10-minute export of MacWhisper meetings into the vault (mini; -run, -teardown)"
	@echo "  make disk-sweep-run             Run the sweep once now (deletes; every step, docker included)"
	@echo "  make disk-sweep-teardown        Unload + remove the disk-sweep agent"
	@echo "  make disk-budget-setup          Load the daily 06:15 disk budget check (measures config/mini/disk-budget.yaml, one signal per row over cap)"
	@echo "  make disk-budget-run            Measure the budget once now (files signals for rows over cap)"
	@echo "  make disk-budget-docs           Re-render the budget table into docs/disk.md"
	@echo "  make disk-budget-teardown       Unload + remove the disk-budget agent"
	@echo "  make ui-sdk-watch-setup         Load the Monday 06:30 UI SDK watch (npm latest + shadcn default base; one basalt-ui signal per trigger; -run, -teardown)"
	@echo "  make ui-sdk-watch-test          Hermetic suite for ui-sdk-watch.ts (fake registry, shadcn and factory)"
	@echo "  make check-record-setup         Load the nightly 02:30 full check that records what each suite reads (-teardown; make check-record runs it now)"
	@echo "  make presence-sync-setup        Load the daily 05:50 presence sync (factory's project list → jkrumm.com and GitHub About; -run, -teardown)"
	@echo "  make presence-sync-test         Hermetic suite for scripts/presence-sync (fake factory, gh and a local origin)"
	@echo "  make doctor-signals-setup       Load the daily 06:45 doctor run: one factory signal per FAIL (-run files now, -teardown)"
	@echo "  make disk-sweep-fstrim-teardown Unload + remove the 4-hourly fstrim agent"
	@echo "  make storage-status             Shares, mounts, free space, mirror and backup age (ARGS=--json; docs/storage.md §Status)"
	@echo "  make external-volume-check      Read-only state of the external volume (mini; silent while attached=false)"
	@echo "  make external-volume-unlock-setup / -teardown  Load or remove the unlock agent (installed when the volume is adopted)"
	@echo "  make fseventsd-watch-dry        Decide now what the fseventsd job would do (never restarts)"
	@echo "  make sudoers-check              Read-only: the passwordless root list is what the host grants (mini)"
	@echo "  make sudoers-install            Install the passwordless root list (mini; sudo once: the owner runs it)"
	@echo "  make maxvnodes-status           Read-only: kern.num_vnodes vs kern.maxvnodes (the issue 1059 trial)"
	@echo "  make maxvnodes-install          Raise kern.maxvnodes to 2x now and at boot (sudo: through ask-human)"
	@echo "  make maxvnodes-teardown         Roll the trial back: stock ceiling, daemon removed (sudo: through ask-human)"
	@echo "  make hc-resume-setup            Dev-host only: load the Claude session resume for herdr-core (-status / -teardown)"
	@echo "  make hc-reap-setup              Dev-host only: load the 30 min herdr-core janitor (-teardown); run once: rd reap [--dry-run]"
	@echo "  make hc-events-setup            Dev-host only: load the herdr-core event recorder (-status / -teardown)"
	@echo "  make kuma-door-setup           Dev-host only: load the Kuma door (:8795, KeepAlive); -restart / -teardown / -gen (monitors for homelab) / -check / -test"
	@echo "  make obsidian-autostart         Dev-host only: start Obsidian at login (agent door for /brain + Hermes)"
	@echo "  make obsidian-autostart-teardown  Unload + remove the autostart agent"
	@echo "  make drift-check-setup          Dev-host only: seed the drift stamps, retire the old drift agent (drift now rides the heartbeat daily)"
	@echo "  make drift-check-teardown       Unload + remove the retired drift agent"
	@echo "  make drift-findings            The factory's mini-drift probe: FACTORY-FINDING lines for aged brew-upgrade drift"
	@echo "  make agent-setup                Both machines: build the pinned host-agent collector, install + load it (host metrics + loopback OTLP → ClickStack, plus mactop)"
	@echo "  make agent-status               host-agent health (LaunchAgent, receiver, export errors, queue)"
	@echo "  make agent-uninstall            Unload + remove the host-agent LaunchAgent (leaves binary, queue, env file alone)"
	@echo "  make lock-at-boot-setup         Dev-host only: lock the screen right after the unattended auto-login"
	@echo "  make lock-at-boot-check         Show FileVault / autologin / autorestart / screenLock / lock state"
	@echo "  make lock-at-boot-teardown      Unload + remove the lock-at-boot agent"
	@echo ""
	@echo "  make caddy-tailnet              Dev-host only: regenerate + validate + reload the clean https://<app>.\$$DEV_DOMAIN doors from config/Caddyfile"
	@echo "  make caddy-dns-build            Dev-host only: build Caddy w/ Cloudflare DNS module (needed for the clean https://<app>.\$$DEV_DOMAIN door; re-run after any brew upgrade of caddy)"
	@echo "  make caddy-boot-order           NEEDS SUDO: order the caddy daemon behind the tailnet address it binds (re-run after any brew upgrade of caddy)"
	@echo ""
	@echo "  make tailscale-serve        Apply this machine's declared serve/funnel bindings"
	@echo "  make tailscale-serve-check  Report drift between declared and live bindings"
	@echo ""
	@echo "  make tailscale-acl-diff     Diff live tailnet ACL vs dotfiles-private (ALWAYS run first)"
	@echo "  make tailscale-acl-pull     Fetch live ACL into dotfiles-private (normalises formatting)"
	@echo "  make tailscale-acl-push     Validate + apply the ACL to the whole tailnet"
	@echo ""
	@echo "  make doctor                 Read-only health of this machine (+ the mini when run from the MacBook)"
	@echo "  make mini-registry-lint     Host registry file vs every repo's mini-services.yaml: duplicate name, label or container (docs/mini-registry.md)"
	@echo "  make mini-ps                Every service on the mini: tier, state, footprint against budget, drift (docs/mini-registry.md)"
	@echo "  make mini-up|mini-down NAME=<service>   Start/stop a registered service (core needs FORCE=1)"
	@echo "  make mini-profile NAME=<work|dev-db> UP=1|0   Start/stop a manual profile"
	@echo "  make mini-macos-update      MacBook-only: apply the mini's pending macOS update, then assert the version moved (YES=1 skips the prompt)"
	@echo "  make planned-restart        MacBook: the restart window — drain, tell the leads, wait for merges/deploys, update, recover, run (REASON=maintenance = plain reboot, no update pending, also from the mini; DRY_RUN=1 prints the steps)"
	@echo "  make restart-resume-setup       Dev-host only: load the after-boot half of a restart started on the mini (-teardown)"
	@echo ""
	@echo "  usage-tracker (token/cost telemetry) is installed by make setup."
	@echo "  Manage it in ~/SourceRoot/usage-tracker — make stats / sources / logs."
	@echo ""
	@echo "  Hermes Agent setup lives in ~/SourceRoot/hermes-agent — run make setup there."
	@echo ""

.DEFAULT_GOAL := help
