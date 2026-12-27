# Remote dev — MacBook → Mac mini

The Mac mini is the always-on dev host: agents, LaunchAgents, Docker, dev
servers. The IU MacBook (`iumac`) is the thin client — editing, the Herdr app, biometric
1Password. Agents run on the mini and outlive the MacBook.

Inventory of machines, repos, agents and doors: `docs/architecture.md`.
Day-to-day commands: the `/herdr` skill (`reference/remote-dev.md` beside it).

## The mental model

Three layers, each solving exactly one problem. **No layer substitutes for
another.**

| Layer | Tool | Solves | Cannot solve |
|-|-|-|-|
| Reachability | **Tailscale** | Stable address + NAT traversal | Nothing above it |
| Persistence + UI | **herdr-core** (`hc`, on the mini) + the Herdr app | Terminals stay alive; per-terminal agent state | Anything about the network |
| Service exposure | **Caddy** | Dev servers over the tailnet, real HTTPS, working WebSockets | Anything about terminals |

Raw `claude --bg` is no longer a lane (`docs/agent-platform.md`). On the phone: Herdr mobile and Hermes.

**`mini` resolves two ways and the resolver picks silently.** The bare name is
LAN-first and `ssh_config` pins neither, so at home the tailnet is not in the
path and the ACL is inert — key-only sshd is the sole boundary there. The
consequence: **an ACL change cannot be verified from the couch.** Test ACL edits
off-network, or against the MagicDNS FQDN explicitly.

## Connecting — the Herdr app

The Herdr app on the MacBook is the window. It links the mini's core as machine `mini` (`hc machine add mini --name mini`,
once; ssh config host `mini`), so the mini's spaces and terminals sit next to the MacBook's (`herdr-app --skill`, MacBook
only, is its manual; the `herdr` skill holds the rules). The core and every terminal run on the mini and the link is
ssh/TCP, so a roam or lid-close ends the *link*, never a terminal: the app reconnects. Terminal-only fallback, no app:
`ssh -t mini hc` (pick a terminal and attach, Ctrl+\ detaches; only while `bash scripts/lib/core-up.sh` says the core is up, since an `hc` call with no core starts one without the keychain).

- **No ssh to the mini needs a 1Password approval, and plain `ssh mini` never
  touches the 1Password agent.** `Host mini` authenticates with the dedicated
  `~/.ssh/id_ed25519_mini` (`IdentitiesOnly yes`; public half
  `config/ssh/authorized_keys.mini`, installed on the mini only by `make
  authorized-keys`, as `restrict,pty,port-forwarding`), so scripts, `rd` and
  herdr-core's launchd-run machine link connect with no agent. It sets
  `IdentityAgent none` + `ForwardAgent no`: connecting to the agent socket inside
  1Password's group container raises macOS's "access data from other apps"
  (AppData) dialog, attributed to whichever background chain ran ssh (seen as
  `gtimeout` from the statusline's usage refresh). OpenSSH disables forwarding
  under `IdentityAgent none`, so **`ssh mini-fwd`** is the alias for the rare
  time the mini needs the human key (1Password agent, `ForwardAgent yes`, own
  ControlPath); the mini's git push uses its own credential. `make doctor`
  asserts both (`ssh -G mini`, `ssh-add -l` over `mini-fwd`).
- **ControlMaster shares one connection across the machine link's several.** `Host mini`
  sets `ControlMaster auto` / `ControlPath ~/.ssh/cm/%r@%h:%p` /
  `ControlPersist 10m` (`mini-fwd` uses `~/.ssh/cm/fwd-%r@%h:%p`, so it never
  reuses the agent-less master); the link, `rd` and scripts open several. `_setup-ssh`
  creates `~/.ssh/cm` — ssh will not, and connections fail without it.
- **`~/.zshenv` is the only file a non-interactive `ssh mini -- cmd` sources**
  (macOS runs `path_helper` from the *login* file `/etc/zprofile`). Without the
  guarded block `_setup-zshenv` appends, remote commands land with no Homebrew on
  PATH. It carries Homebrew and `~/.local/bin` (`claude`, `secrets-run`,
  `imgcli`), and is appended, not symlinked — other installers write to it too.
  A block of its own sets `no_nomatch` under `CLAUDECODE` (`config/zsh/AGENTS.md`).
- `SetEnv TERM=xterm-256color` on `Host *` pins a universally-present terminfo;
  TERM is the one variable `SetEnv` passes without server-side `AcceptEnv`.

## herdr-core on the mini

The core is upstream's `Herdr Core.app` (official installer; `make herdr-core-setup`, both machines). On the mini the
`com.jkrumm.herdr-core` LaunchAgent is a one-shot **starter**: `serve` detaches into upstream's own launchd job and the starter
exits; on the MacBook the Herdr app starts the core. `make herdr-core-status` prints version, core up and responsibility. It
holds state with no viewer attached. How it runs, updates, grants: `docs/herdr-core.md` §How the core runs now.

- **Never start a core from ssh.** Any `hc` call, `hc connect` and the MacBook's link included, auto-starts one when none runs,
  and a core born in an ssh session has no keychain (the `ssh mini 'claude …'` trap, below). Scripts check
  `scripts/lib/core-up.sh` first (the socket answers AND a launchd-born core exists).
- **A core's environment is every terminal's**, and `hc run` forwards nothing: an account is chosen on the command
  (`env CLAUDE_CONFIG_DIR=… claude`, none = `iu`), never inherited. launchd's clean env also keeps `CLAUDECODE` out of every terminal.
- **Updates are `make herdr-core-update`** (the official `hc update`), in a quiet window on each machine, never with `FORCE=1`; terminals keep
  running, an update can end programs inside them (upstream #133) and `hc-resume` repairs those. No unattended job. Never
  `hc server restart|stop` or `hc machine update mini` outside that; keep both machines on one `hc` version (`hc machine ls`).
- **Full Disk Access sits on `Herdr Core.app`** (one human grant per machine), so no program in a terminal freezes on a TCC
  dialog nobody sees. `make tcc-probe` proves it, including who macOS holds responsible for the core and every holder (`docs/tcc.md`).
- **A core restart loses no process; a lost program is replaced by a shell.** `hooks/hc-session-label.ts` labels a Claude terminal
  (`jk.claude.session`, `jk.claude.config`) and `com.jkrumm.hc-resume` (`make hc-resume-setup`) types `claude --resume <id>`
  under that account into the kept shell, with `--model` and `--effort` taken from the terminal's argv. A conversation has also told
  the core how to start it again, so the core does that first and hc-resume waits 60 s (`docs/herdr-core.md` §Resume pacing). The `c` launcher's env is
  not restored; shells, servers and the in-flight turn are lost. A terminal labelled `factory.key` is never typed into: the factory brings it back. The exception is a `plan:<repo>` key (the planning tabs), which the factory never resumes, so hc-resume does.
- **Janitor and recorder.** `com.jkrumm.hc-reap` (`make hc-reap-setup`, every 30 min → `rd reap`, log
  `~/Library/Logs/hc-reap.log`) closes terminals of finished agents. `com.jkrumm.hc-events` (`make hc-events-setup`) appends the
  core's event stream to `~/.local/share/herdr-events/YYYY-MM-DD.jsonl`, with a gap marker on `missed` or a core restart.
- **`HC_TERMINAL_ID` is how an agent knows it is in a core terminal** (`t7`; `mini/t7` from another machine), which makes the
  `herdr` skill inert on a plain shell. It is inherited at spawn, not tracked: `hc get` is the live state.
- **cmd-e opens `Projects/<repo>.md`** from `~/SourceRoot/brain` in `$EDITOR`: the `jk-keys` mod runs `scripts/brain-note.sh` for
  the focused terminal's repo as a peek over the tab (`scripts/herdr-app-keys.sh` binds the key). The script creates the page if
  absent (house frontmatter, wikilinked from `Projects/Projects.md` — new pages must stay wikilinked or `vault-lint` warns).
  **Per repo, not per space.** A mini terminal edits the mini's checkout, where the brain-sync lane never commits — the note
  lands via the nightly `brain-backup` sweep.

### Janitor rules and `rd` detail

Moved verbatim from `AGENTS.md`.

- **`factory issue new` / `factory issue list` / `factory signal file`:** the Issue path, the preferred way to start work that should ship on its own. The bare factory CLI on the mini, which resolves the owner token itself: `rd` no longer wraps it or carries secrets for it. `factory issue new --repo <repo-name-or-path> --title … --facts @file.json|- [--after <id>] [--key <key>]` files; `factory issue list [--repo <name>] [--state open|closed|all]` lists; `factory signal file --from agent:<repo> --title … --text …` reports a finding or friction for triage. `factory issue schema` prints the filing contract (facts keys, example, limits), the single source; this repo keeps no copy.
- **`rd reap`:** `rd reap [--dry-run]` — the janitor (`scripts/hc-reap.py`, `com.jkrumm.hc-reap` every 30 min): closes the terminal of a factory-spawned agent that is done/idle > `REAP_IDLE_H` (12) with a clean, pushed checkout; never a working/unknown agent or a dirty/unpushed tree (it messages those instead); first of all it leaves alone any terminal without a `factory.key` label (the owner's own sessions; the one exception is the 7-day orphaned-shell rule below) and any `factory.key=plan:<repo>` tab (the factory's planning tab); closes an orphaned login shell (live, no status, no name, no `factory.key` or Claude session label, program and foreground a shell, no children, its `turn` (rises as commands run) unchanged for 7 days of hc-reap observations, remembered per terminal in the state file, a first sighting starting the clock; never a `plan:` tab or a named terminal). Log: `~/Library/Logs/hc-reap.log`

### Sidebar groups

The Herdr app's `jk-spaces` mod draws the folders: `config/herdr-app/groups.json`
declares the taxonomy (linked to `~/.config/herdr-app/groups.json` by `make
herdr-app-setup`), a space joins the group naming its repo, the rest land in
`OTHER`. Adding a
repo is one line in the JSON: `make herdr-app-setup` (the MacBook runs it after a
pull that touches `config/herdr-app/`) opens a mini space for every listed repo
that exists on the mini, with or without a terminal in it (`noMiniSpace` lists
the exceptions). A repo not cloned on the mini is skipped, so listing one before
it exists there costs nothing.

## Putting work on the mini

The app answers "how do I go look at the mini". The commoner question is "how do I
put work there and check on it", which needs no terminal.

`scripts/remote-dev.sh` (`rd`) routes off the `~/.config/secrets/backend` marker
— local on the mini, one ssh hop from the MacBook. Commands take a repo **name,
never a path**; resolution happens on the far side across `~/SourceRoot` and
`~/IuRoot`.

| Command | Does |
|-|-|
| `repos [filter]` | repos on the host, branch + dirty count |
| `work <repo> [<prompt…>]` | the owner's own session: labelled tab + claude in the repo's space, **idempotent** (reports a running agent, never stacks); an optional prompt is claude's first message (human-attended: no solo flag) |
| `agents` | every roster, one line per agent (`SOURCE NAME STATUS CWD ID`), deduped on Claude session id |
| `rd read <agent>` / `rd say <agent> '…'` | watch / steer without attaching; both take an address, a terminal name, a repo name or a cwd |

**No silent drop.** A verb that takes no (more) arguments and gets extras (`repos a b`, `agents x`, `read a b c`, `reap x`) exits 2 with a `usage:` line and starts nothing. Covered by `scripts/remote-dev-say.test.sh`.

**On herdr-core (`hc`).** Every verb runs on the core (`docs/herdr-core.md` §Port design, §Spawn contract). Three rules hold:

- **`rd` never starts a core.** Any `hc` call, `hc connect` included, auto-starts one when none runs, and a core born in
  an ssh session has no keychain. So every verb that touches terminals first runs `scripts/lib/core-up.sh` and stops with its why and fix in the error when no
  launchd-born core answers. No verb calls `hc update` or `hc server restart|stop`. `HC_SESSION` (a scratch core in tests) skips the check.
- **A spawn goes over the API** (`hc connect`, `terminal.run`), because the CLI's `hc run` cannot pass `env` and a core's
  own environment is every terminal's. It always sets `cwd`, `keep`, a `name` (the agent name; `f-<hash>-…` when it would
  read like an address, `t7`), argv `["claude", flags…, "<prompt>"]` (the prompt is the last argument, nothing is typed
  later; a prompt starting with `-` is refused) and `env`: `FACTORY_SESSION`, `FACTORY_ROLE` (when there is a role),
  `USAGE_LANE`, and the pick: `CLAUDE_CONFIG_DIR` for a Claude account, **absent for `iu`**, never empty, never
  inherited, plus the `CLAUDE_ACCOUNT_PICKED` marker. `work` is a tab: labels `herdr.space=<id>` +
  `herdr.tab=tb-<hash of the agent name>` and `no_parent`, so the terminal outlives whoever spawned it; the tab is then
  named by compare-and-set `doc.set` on the `herdr-app` doc (retried on `conflict`, best effort). The space is the doc
  entry whose `folder` is the repo root, else `sp-<repo>-<hash of the full root>` — HcRunner's rule, so a factory spawn
  and an `rd` spawn land in the same space. A fallback id is a new space: `rd` first seeds its doc entry (`name` = the main checkout's basename, `folder` = the main checkout root, never a linked worktree: git's common dir) by compare-and-set, because the app would otherwise adopt it with no name and the first terminal's cwd as the folder.
- **Bounded, and only ours.** Every `hc` call runs under the host's `timeout`/`gtimeout` (`RD_HC_TIMEOUT_S`, 30 s). A
  spawn that gets no answer reports `uncertain` and points at `rd agents`; it is never retried. `read` and `say`
  see only the dev host's own terminals (a linked machine's `mini/t3` is dropped; `rd agents` lists them all).

Waiting on a terminal: `hc wait <t>` (`--output X` for a program), never `sleep`. An agent the factory started is waited on with `factory issue defer <id> --attempt <n> --after issue_<m>` (a lead's verb: it ends its turn and the factory wakes it).

`rd agents` prints one line per agent: `SOURCE  NAME  STATUS  CWD  ID`, the status being hc's own word (`working`,
`idle`, `done`, `blocked`). **That text is a contract**: tooling greps it for agent names and `blocked`
(pinned by the `scripts/remote-dev-*.test.sh` suites). Sources: `hc` (an agent terminal: it reports a status or runs `claude`
itself — a plain shell is not one), `bg` and `interactive` (`claude agents --json`).

`say` on an hc terminal is `hc send`: it pastes the text and presses Enter once nobody is typing. A **blocked** agent is
refused (`NOT delivered: … blocked on a dialog`; the text would answer its dialog; `rd read` it and answer by hand),
and a working one queues the message (`queued: agent busy`). `read` is `hc read --lines N` (`[src]`: a line count, `visible` for the
screen). Names resolve against the live agents' address, terminal name, `factory.key` label, cwd and the cwd's
basename; two matches stop with the candidates listed.

Hermetic suites: `scripts/remote-dev-*.test.sh` against `scripts/remote-dev-fake-hc.sh`
(a fake core; never a real one).

`work` is idempotent because two agents in one checkout is the file-ownership
hazard, except across terminals where you cannot see it happen. `agents` dedupes on
the Claude session id (hc: the `jk.claude.session` label; the daemon:
`sessionId`) — otherwise one Claude in a terminal reads as two agents racing a tree.

Lanes start agent work (`docs/agent-platform.md`): a factory Issue (`factory issue new`, `factory issue list` lists), `@implementer`, or Hermes's `rd work` on the owner's word. `agent-dispatch` and
`rd bg` were removed 2026-10-04. <!-- cli-refs: ignore -->

**Never `ssh mini 'claude …'`.** Claude Code's Max credential lives in the
**login keychain**, unreachable from an ssh session, so that spelling comes up
`Not logged in`, silently falls back to API billing, and still looks healthy in
`claude agents`. The core is a LaunchAgent inside the GUI session, so
anything it spawns (terminals, `rd work`) has keychain access, and the mini's
auto-login brings the keychain up unlocked at boot.

**`config/zsh/claude-auth.zsh` is an armed fallback** (inside the one `claude()` zsh function, which also picks the account — `docs/claude-accounts.md`): it resolves `op://mini/claude/oauth-token` via `secrets-run` into
`CLAUDE_CODE_OAUTH_TOKEN` — **never `ANTHROPIC_API_KEY`**, which flips billing to
API credits. It probes the keychain credential first and **uncached** (a cached
verdict once suppressed the fallback for an hour while `claude` ran with no
credential at all). It is a **function**, not a `~/.local/bin` shim (the updater
rewrites that path), passes the token by **prefix assignment** (not `env VAR=…`,
which leaks into `ps auxww`), and self-gates on the `cache` backend marker. Only
the keychain-dead-*and*-token-dead state fails the heartbeat. **Restore the
keychain credential with `/login` in a core terminal on the mini** rather than
minting a token: it is a one-year credential with no refresh and no reliable
revocation. The token applies to the **default account only**
(`CLAUDE_CONFIG_DIR` unset = `iu`); a non-default account dir never gets it, a dead
login there just prints a `/login` hint.

**Accounts on spawn** (`docs/claude-accounts.md`): `rd work` runs
`claude-account pick --lane interactive` on the host before creating the terminal and passes the
result as `CLAUDE_CONFIG_DIR` in the spawn's `env` (absent for `iu`); the output line
carries the pick reason. No Claude account with room pauses the spawn (`rd` refuses to spill to IU;
`--kind opencode` is rejected). `rd agents` / `rd read` merge `claude agents --json` across every
enabled account.

**A second agent (`--tab`).** `rd work <repo> --tab <label>` starts another agent beside a running one, in its own tab of
the repo's space, named `<repo>-<label>` (over 32 characters is refused; that name is its idempotence key and what `rd read`,
`rd say` and `rd agents` find). It shares the checkout, so it is for work that does not edit it (a planning sitting):
two editing agents in one tree still race. Without `--tab` any agent in the repo, a tab one included, counts as running.

**Factory session key.** `rd work` also passes `FACTORY_SESSION=<agent name>` in the spawn's `env`
(`spawn_env` in `scripts/remote-dev.sh`; the name is the terminal's name). The software-factory hooks (source: software-factory `integrations/claude-code/hooks.json`, rendered into settings by `_render-settings`, `docs/hooks.md`) run
only when it is set. `RD_STARTED_BY` is copied into the same `env` when it is set in `rd`'s own environment (Hermes's session skill prefixes every start with `RD_STARTED_BY=hermes`): `hooks/hermes-notify.ts` pushes a session's Stop and Notification to the owner's phone only when it is `hermes`, so his own sessions stay silent. Covered by `scripts/remote-dev-factory-env.test.sh`.

**Contracts.** What `rd` calls on the factory (`health`, `role get`, `session note`) are documented in software-factory `integrations/rd/README.md`.

**Role table (`--role`).** `rd work --role <role>` takes the tier and effort from the factory's role table:
`factory role get <role> --format json` → `{"role","tier":"haiku|sonnet|opus","effort":"low|medium|high|xhigh|max"}`,
no token needed. The tier goes to Claude as `--model <tier>` (the alias, never a model id), the effort as `--effort`.
Without `--role`, `rd work` starts bare. **Fail open:** `factory` missing, non-zero exit, no answer within 2 s, or JSON
off the schema costs one stderr line and the spawn keeps today's defaults. A role the factory says does not exist, or
a malformed role name, is a usage error (exit 2), raised before anything is created. Covered by
`scripts/remote-dev-factory-env.test.sh`.

**`rd say` and the factory.** `say` asks `factory health` first (`timeout 3`, once per command; `RD_NO_FACTORY=1`
skips it; a host with no `timeout`/`gtimeout` has no factory path). Answers → `factory session note <agent> <text>`:
held while the agent works, typed at its next prompt, confirmed by its next turn. The factory answering
`error.kind` `not_found` for the session, or an agent with no name, falls back to `hc send`. Any other failure (a
timeout, a dropped hop) may have recorded the note: NOT delivered, never re-sent. `RD_DRY_RUN=1` never probes.

## Dev-server doors

**`config/Caddyfile` is the single app registry.** Every
`<name>.test { reverse_proxy localhost:PORT }` block gets a clean
tailnet door at the next `make caddy-tailnet` on the mini (a plain `caddy reload` leaves it missing); the app also needs its
row in the service registry (`config/mini/AGENTS.md`). `~/.config/caddy-tailnet.ports` is
**opt-out only** (`exclude <name>`), not a second list; it used to be one and the
two drifted silently (17 apps vs 4). `~/.config/caddy-tailnet.conf` carries
`DEV_DOMAIN` and the Cloudflare token path.

Apps that must not be named in the tracked Caddyfile (work repos, internal services) go in the
untracked `~/.config/caddy-tailnet.apps` instead — one `<name> <port> [rewrite]` per line, merged into the same
registry; they get the clean tailnet door only, no `.test` twin.

To also serve a registry app at a fully-qualified name outside `DEV_DOMAIN`, list it in the untracked
`~/.config/caddy-tailnet.hosts` (`CADDY_TAILNET_HOSTS` overrides the path) — one `<fqdn> <app-name>` per line,
`#` comments and blanks ignored, a missing file means no extra doors. Each line becomes its own site block after
the wildcard block (a wildcard cert never covers another zone's names), with its own Let's Encrypt cert via the same
Cloudflare DNS-01 token, the same homelab/VPS source guard and the app's own path restriction / Host rewrite, but no
landing page. The generator refuses a name that is or sits under `DEV_DOMAIN`, the landing page's host, an unknown or
excluded app, or a duplicate. The A record pointing `<fqdn>` at the host's tailnet IP is a DNS-only step; the IP
never enters git. Covered by `make caddy-tailnet-test`.

**Held door.** A `lb_try_duration` in a `.test` block is copied to every tailnet name of that app: Caddy retries a
refused connection, writes included, for that long. Only `argo-live.test` has it (8 s), because every Argo deploy
restarts the API. After changing it, run `make caddy-tailnet` (it reloads Caddy).

| Door | URL | Scope |
|-|-|-|
| Local | `https://<name>.test` | this machine only (`bind 127.0.0.1`; dnsmasq wildcards `*.test` → 127.0.0.1) |
| Clean | `https://<name>.mini.jkrumm.com` | tailnet — one wildcard site block, Cloudflare DNS-01 cert, ACL `tag:devhost → tag:mac/tag:phone/tag:tablet` on `tcp:443` |

While the ACL still grants `tag:homelab` / `tag:vps` `tcp:443` on the whole mini (a portless grant cannot be narrower; removal is pending a MacBook-side `make tailscale-acl-push`), `scripts/caddy-tailnet.sh` reads those peers' tailnet addresses from `tailscale status` and makes the wildcard block answer `403` to them for every host. Drop `GUARD_SRC_TAGS` once the grant is gone.

| Command | Purpose |
|-|-|
| `make caddy-tailnet` | Dev host only: regenerate the tailnet door, validate, reload |
| `make caddy-dns-build` | Dev host only, one-time and after any `brew upgrade caddy`: rebuild Caddy with the Cloudflare DNS module |

The registry is read with `caddy adapt` + a walk of the route JSON
(`scripts/lib/caddy-registry.py`), **never regexed** — snippet imports and
`fpp.test`'s `header_up Host` variant defeat regex. A block that cannot be
reduced to one name+port is **skipped, never guessed at**; an empty registry is
refused. The generated include is untracked: it holds the tailnet IP and the
Cloudflare token (chmod 600).

- **Upstreams dial `localhost:PORT`, never `127.0.0.1:PORT`** — Vite, finding its
  port held on another address, binds **`::1` alone** and still prints `ready`;
  an IPv4-pinned upstream then 502s against a running app.
- **One site block for every app, never one per app** — Caddy 2.10+ issues one
  wildcard cert per block and N blocks would race Let's Encrypt's ~50/week.
- **`bind <tailnet-ip>` on the wildcard block, `bind 127.0.0.1` on every `.test`
  block** — otherwise Caddy takes `0.0.0.0:443`, answers on the LAN, and the two
  listeners collide.
- **`servers { protocols h1 h2 }` disables HTTP/3 globally** — quic-go's
  1280-byte initial packet exceeds the tailnet MTU (caddyserver/caddy#7885),
  giving intermittent Chrome-only failures.
- **502 vs 403**: 502 = dev server not running; 403 = running and rejecting the
  Host header — add `.mini.jkrumm.com` to `server.allowedHosts` (Vite/Astro) or
  `*.mini.jkrumm.com` to `allowedDevOrigins` (Next — **no leading-dot support**).
- **Every listening port needs an ACL grant and the failure is silent** (no
  refusal, no log line, just a timeout). There is no dev-port range: reach a dev server through its `.test` door.
- **DNS negative-caches at two layers**: the LAN router (~30 min after a new A
  record) and macOS `mDNSResponder`, which `dscacheutil -flushcache` does **not**
  clear — only `sudo killall -HUP mDNSResponder`. `check_dev_vhosts` uses `dig`,
  so it can report "in sync" while a browser still shows ERR_NAME_NOT_RESOLVED.
- **`brew upgrade caddy` silently reverts the DNS module** and nothing fails
  until the wildcard cert misses a renewal ~60 days later — hence the pin, and
  hence `check_dev_vhosts` asserting module, cert days-left, A-record drift and
  file permissions every 5 minutes.
- **Caddy reads tailscaled's cert material because it runs as root**; a non-root
  Caddy silently cannot. Caddy rather than more `tailscale serve` rows because
  Tailscale #18827 drops WebSockets through serve/funnel every 10–40 s.

**`https://apps.mini.jkrumm.com` lists every app** with port and live status,
answering at any *unmatched* name too, so a typo shows what exists. Status comes
from generated `handle /_up/<name>` routes nested inside the wildcard fallback
(each with `rewrite * /`, or a healthy app 404s on its own probe path) —
same-origin, no daemon, no CORS. It also lists live `tailscale serve`/Funnel rows
from tailscaled: a snapshot, not a drift check. The apex `https://mini.jkrumm.com`
is a second subject on the same site block — a wildcard cert covers one label only,
so the apex gets its own cert and needs its own A record — and falls through the
host matchers to the same landing page.

The page also lists every registry service by tier with its state, footprint against budget and a Start or Stop button,
and a stopped dev server's door wakes it: Caddy hands the door's 502 to the control endpoint, which starts the service and
answers a page that reloads until the door answers (`docs/mini-registry.md` §Apps page). The wake never fires for the
page's own `/_up` probes, which keep their 502.

## Phone

Notification hooks push to the phone when an agent needs input.

Claude Remote Control is not used: it was spiked on 2026-12-09 (it connected on `me2` and `me`) and removed at the owner's call; on the phone, work goes through Herdr mobile, Hermes and Iris.

## Inbound and outbound access

### Inbound: MacBook → mini (OpenSSH)

`make remote-access` (opt-in per machine, not in the default `setup` chain)
installs the public keys from `config/ssh/authorized_keys` plus the sshd
hardening drop-in (`config/sshd/200-hardening.conf.template`): no root, no
passwords (both `PasswordAuthentication` **and** `KbdInteractiveAuthentication`
off — required under macOS `UsePAM yes`), `AllowUsers <you>`, agent forwarding
on. Guarded on `authorized_keys` being non-empty so it cannot lock out SSH.
Remote Login / Screen Sharing toggles are best-effort (TCC/SIP usually need
System Settings → General → Sharing).

Two boundaries gate this: the ACL (`tag:mac → tag:mac` on 22/5900) and key-only
sshd. Keep the router free of any WAN forward for 22/5900 — that bypasses both.

- **The mini cannot verify its own inbound SSH** (no key for itself, and the
  1Password agent cannot sign headlessly) — verify from the MacBook.
- `launchctl print system/com.openssh.sshd` → `state = not running` is
  socket-activation idle, not a fault. Check `netstat -an | grep '\.22 .*LISTEN'`.

### Outbound: no human, so each path routes around biometrics

- **homelab + VPS → Tailscale SSH.** tailscaled authenticates the tailnet
  identity (`tag:mac` ACL); OpenSSH auth is `none`. Zero keys, zero prompts — a
  stolen mini holds no server credential, and revocation is removing the device.
- **GitHub → HTTPS + a secrets-cache credential helper.** `make git-headless`
  (opt-in, cache-gated) writes `~/.gitconfig-headless`, rewrites remotes to HTTPS
  and points the helper at `scripts/git-credential-secrets-cache` →
  `op://mini/github/token`. It replaced a `gh` keyring token that **exits 0 with
  an empty body on expiry**, so git fell through to prompting and reported
  `could not read Username` — a transport error for a credential problem. The
  cache helper has no session dependency (no login keychain, no GUI session, no
  forwarded agent), so it resolves identically from a LaunchAgent, a `--bg`
  daemon, a core terminal and a shell. It is deliberately **not** Hermes's read-only
  token (403 on push); the split allows independent rotation and contains
  accident, not a compromised agent — anything with `secrets-run` reads every
  cached ref.

### mini → iumac — the reverse reach, on :2222

`ssh iumac '<cmd>'` runs any command on the MacBook and `ssh -t iumac` opens a
shell. The ACL (`tag:mac → tag:mac`) is the boundary: who holds the mini's key
holds the MacBook account. What was missing was auth, since macOS ships no
Tailscale SSH server.

- **The key** is `~/.ssh/id_ed25519_iumac` on the mini (mode 600, no passphrase,
  never enters 1Password or the cache), installed from
  `config/ssh/authorized_keys.iumac` by `make authorized-keys` (on the MacBook)
  as a forced command, `scripts/iumac-gate.sh`, with no `restrict`: pty, port
  and agent forwarding are allowed (the mini's `Host iumac` forwards no agent).
  The target skips the mini itself: both halves there turn an outbound-only
  credential into an inbound one. After a change to the key line, retire the
  mini's multiplexed master first (`ssh -O stop iumac`): a `ControlPersist`
  connection opened earlier keeps the options of the line it authenticated with,
  so a test through it proves nothing.
- **The dispatcher.** A known verb (table below) runs its fixed action; anything
  else runs as given in the account's login shell (`$SHELL -lc`), an empty
  command as an interactive one. `scp`, `rsync` and `git` go that way. A request
  with a shell metacharacter is never a verb (the two iu-portal scrape literals
  aside); a verb with arguments it does not take is `refused: <verb>`, 126
  (`true` and `rsync` are programs too, so their other forms run in the shell).
  The log has one line per connection, the verb or `shell`, never arguments.
  The shell is a plain sshd session: no SSH identity, no Full Disk Access, no
  Touch ID.
- **The verbs** (callers send exactly these words; payloads travel on stdin):

  | Verb | What it does on the MacBook |
  |-|-|
  | `true` | probe |
  | `gui-run` | stdin = request JSON; `human-queue.sh gui-run` (native dialog, runs only on a click) |
  | `notify` | stdin: title line, then text; native notification |
  | `open-url` | stdin: app name (or empty), then an https URL; `open` |
  | `login-forward` | the mini's login finishes on the approve click. stdin: app name (or empty), port, the https authorize URL. Refused unless the port is 1024-65535 and the one in the URL's loopback `redirect_uri` and nothing listens on it here; then `ssh -N -L 127.0.0.1:<port>:127.0.0.1:<port> mini` (our own key to the mini), `open` of the original URL, the answer `forwarded` (or `failed: port-busy|forward|open`, exit 1: the mini falls back to the code dialog). Holds the forward while its stdin is open, at most `IUMAC_GATE_FORWARD_MAX` (3600 s); closed with the verb |
  | `login-code` | stdin: account id. A native dialog with a text field (`Claude login <id>: paste the code from the page`, `IUMAC_GATE_DIALOG_SECONDS` 900 s); prints what was typed, exit 1 on cancel/empty/timeout. The answer is never logged |
  | `in-use` | `active` (unlocked, input within `IUMAC_GATE_ACTIVE_MAX` 300 s), `idle` or `locked`. Read only |
  | `relogin <id> [--visible]` | `claude-relogin.sh <id> --machine macbook [--visible]` |
  | `account-usage` | `claude-account usage --json` |
  | `account-snapshot` | `scripts/claude-account-snapshot.sh` (plain-ssh fallback) |
  | `account-snapshot-core` | the same through the MacBook's own core; exit 99 = core not up |
  | `herdr-glance-sync` | `scripts/herdr-glance-sync.sh`: pull the live factory release's `jk-glance` through the MacBook's core, check it, swap it in and reload the Herdr layout when it changed. No arguments. The caller is the mini's factory post-deploy hook (`scripts/factory-post-deploy.sh`) |
  | `claude-account-sync` | `scripts/claude-account-sync.sh`: pull the built file of the factory accounts package from the live release (`hc exec --on mini cat`), swap it into `~/.local/share/claude-account/claude-account` only when it differs and `--version` names the package. No arguments. Same callers as `herdr-glance-sync`, plus `make herdr-app-setup` |
  | `account-version` | `claude-account --version`; the mini's doctor row compares it with its own |
  | `term-ls` | `agent-note.sh ls-local`: the MacBook core's terminals that take notes (label `jk.notes=accept`): id, name, program, state, space. No screen text. No arguments |
  | `term-note` | stdin: target id, sender, body; `agent-note.sh deliver`: types one marked note into that terminal if it takes notes (*Agent notes*, below). No arguments |
  | `hc-version` | `hc --version` |
  | `dotfiles-sync` | `scripts/macbook-sync.sh`: fast-forward `~/SourceRoot/dotfiles` from the public repo over https (no identity), then run the `make` targets of `config/macbook-sync.tsv` whose path prefix any commit of the pulled range touched, a later reverted one included (rows: `herdr-app-setup`, `claude-account-link` for `scripts/claude-account-sync`). The last commit whose targets all passed is kept in `~/.local/state/macbook-sync/applied`; while it trails HEAD the next call runs the targets from there, also with nothing to pull. Refuses a dirty tree, a branch other than master and a diverged master; exit 1 on a refusal or a failed target |
  | `report <name>` | one fixed read-only command from `config/macbook-reports.tsv` (`name<TAB>command`; rows `smb-mounts`, `ntfy-mac-update-check`, `iumac-gate-log`, `macwhisper-schema`: the schema of MacWhisper's database, from a `.backup` snapshot), run with `bash -c`, stderr merged into stdout, 60 s, output cut to 64 KB, the last line `[exit N]`. Exit 0 whenever the command ran, whatever it exited with; an unknown name is `refused: report`, 126. A row needs no secret, no write and no network beyond the command's own; a report an Errand's check names is mirrored in `apps/server/src/domains/errands/triage.ts` in software-factory (`MACBOOK_REPORTS`), so such a row is added in both; a row reaches the MacBook with the next `dotfiles-sync` |
  | `file-ls` | stdin: path (empty: the home folder), `depth=<1-5>`, `newer=<minutes>`; lists any folder (*Files*, below). No arguments, like both below |
  | `file-get` | stdin: path; a tar of that file or folder on stdout (*Files*, below) |
  | `file-put` | stdin: target folder (empty or relative: in `~/Inbox/mini`), then a tar; adds the files, never replaces one (*Files*, below) |
  | `repo-pull <name>` | `git -C ~/SourceRoot/<name> pull --ff-only` over https with no ssh identity and no agent (an ssh remote of github.com is read as https), stderr merged into stdout, 5 min. `<name>` is `^[a-z0-9][a-z0-9._-]*$`, never `dotfiles` (that is `dotfiles-sync`) and never contains `..`; the checkout must exist and hold a `.git`, else `refused: repo-pull`, 126. Exit is git's: 0 level or fast-forwarded, non-zero on a dirty tree, a diverged branch or an auth failure, 124 on the time limit. Runs no make target and no hook beyond git's own |

  The `rsync` verb is a `--server --sender` pull of one of the four usage-tracker stats dirs or
  `~/.local/share/macbook-proof/`; every other `rsync`, and `scp`, runs in the shell. The folders macOS
  protects are reached through the three file verbs (*Files*, below).
  `dotfiles-sync` means whatever the mini pushes to dotfiles master runs on the MacBook on the next call, with no human pull between; the fixed verb, ff-only and the closed target list stop an accident, nothing more. A new target is a row in `config/macbook-sync.tsv`, and it must need no 1Password, sudo or SSH identity. The first call needs the MacBook to have pulled once by hand (the verb lives in the pulled gate). The factory's `place` Errands (a MacBook command with no secret) are the caller. Work that needs the human (biometric `op`, Touch ID, a physical
  action) goes through `ask-human.sh ask '…' --cmd '…'`: the human sees the exact
  string and approves it. Installers that write to the MacBook
  (ntfy-mac's `make install-macbook` push of a development build, usage-tracker's
  `iu-portal-setup`) run from the MacBook's own terminal when they need one
  (ntfy-mac releases update themselves through Sparkle).
- **The door is our own userland sshd on :2222.** iumac's MDM pins the Remote
  Login SACL (`com.apple.access_ssh`) to `IT-Admin` and re-drops the account
  every check-in, so **:22 accepts the key then closes the session with no sshd
  log line**. The SACL is a PAM check (`pam_sacl.so` in `/etc/pam.d/sshd`) and
  PAM runs only under `UsePAM yes`, so `dotfiles/tailnet-sshd/`
  (`make tailnet-sshd-setup`, MacBook-only) runs Apple's `/usr/sbin/sshd` with
  `UsePAM no`, pubkey-only, on the same `authorized_keys`, bound to
  `127.0.0.1:2222` behind a `tailscale serve --tcp 2222` forwarder (self-healing
  across tailscaled restarts and IP changes) under `com.jkrumm.tailnet-sshd` (a
  GUI-session Agent, not a root daemon). Only tailscaled listens externally, so a
  corp LAN portscan finds nothing on 2222. ACL `tcp:2222` on `tag:mac → tag:mac`;
  `make tailnet-sshd-status` asserts both halves.

- `Host iumac` pins `Port 2222`, `IdentitiesOnly yes`, **`IdentityAgent none`** —
  not optional on the mini, where `SSH_AUTH_SOCK` points at the 1Password agent
  and any target consulting it *hangs* rather than fails. `op` needs the human,
  so it runs through `ask-human.sh ask '…' --cmd '…'`: the command runs in their
  own session (Touch ID).
- **TCC: stage files out, do not grant Full Disk Access.** The door reads home
  root, `~/SourceRoot`, `~/.claude`, `/tmp` and is blocked from `~/Downloads`,
  `~/Desktop`, `~/Documents` and cloud folders — the file verbs reach those through
  the MacBook's core and a staging folder (*Files*, below). FDA on `/usr/sbin/sshd` is the most EDR-flagged TCC grant
  there is, cannot be scoped to this door (same binary as the system sshd), and
  undoes the low profile it exists for.
- **Renaming a device: verify `DNSName`, not `HostName`** —
  `tailscale set --hostname` does not move MagicDNS on a registered device (only
  the admin console does), and the mismatch fails at name resolution while
  looking like a broken key.
- **Scope:** the key is a login on the MacBook account;
  `op://Private/*` needs a biometric prompt a stolen key cannot answer. Access
  model: `dotfiles-private/docs/access-model.md`.
- **Also the transport for `ask-human.sh … --push`** (see *human-queue*, below):
  it sends the `gui-run` verb, which shows the exact string in a human dialog
  and runs it only on a click.


### Files — list, fetch and drop with no dialog

A file on the MacBook is never a request to the owner. On the mini:

```bash
macbook-file ls [<path>] [--depth 1-5] [--newer <minutes>]   # no path: the home folder
macbook-file get <path> [<local-dir>]                         # one file or folder; an existing local name is refused
macbook-file put <local>... [--into <folder>]                 # into ~/Inbox/mini; a bare folder is below it, ~/... or /... is that folder
```

Any MacBook path, written from its home (`Documents/Offenbach`; a `~` the mini's shell expanded is read the same) or absolute (`/Volumes/…`). Spaces, umlauts and quotes need nothing special: the path travels on stdin. Exit 69 MacBook unreachable, 99 its core down (open the Herdr app), 126 refused with a `reason:` line, 1 failed.

- **Transfers** (`scripts/lib/macbook-file-serve.py`): links and special files inside a fetched folder are skipped and counted. The mini sends a link as the file it points to; the MacBook side of a put takes files and folders only, merges into existing folders and refuses whole when any file exists. It never replaces or deletes a file, and it does not write through a link below the target folder.
- **TCC**: sshd cannot open Documents, Desktop, Downloads or other volumes, so `file-ls`, `file-get` and a put outside the inbox run the helper through the MacBook's core (`hc exec`, covered by the Full Disk Access of `Herdr Core.app`; no further grant, `docs/tcc.md`). `hc exec` carries at most 8 MB each way, so the data goes through `~/.local/share/macbook-file/stage/`: sshd streams it as a tar out of there, or unpacks into it. A put into the inbox needs no core. The core is checked with `lib/core-up.sh` first: a bare `hc` call over ssh would start a stray one.
- **Limits** per transfer: 4 GiB and 20000 files; a listing is cut at 5000 lines.
- **Log**: `<verb> allow|refuse:<word>|fail:<word> dir=out|in`, never a path or a file name.

Tests: `scripts/iumac-gate.test.sh` (§files, with `macbook-file` against the gate).

### Agent notes — agent to agent, both ways

An agent on one machine messages an agent terminal on the other without the owner carrying the text. One command, the same on both machines (`scripts/agent-note.sh`, linked to `~/.local/bin/agent-note`):

```bash
agent-note ls [mini|macbook] [--json]    # terminals that take notes: <machine>:<id>, program, state, name, space
agent-note <machine>:<terminal> "<text>" # or `-` to read the text from stdin; <terminal> is an hc id (t7)
agent-note accept [--off]                # this terminal takes notes (default) / takes none until the next session start
```

Exit 0 delivered, 75 queued (below), 64 refused (reason on stderr), 69 the other machine is unreachable or this one has no core up (`ls` also when a terminal list cannot be read: never an empty list instead).

**What happens to a note.** An idle or done terminal, and a working Claude Code (it queues the text as its next input), get it at once. A blocked terminal (never typed into: the text would answer its dialog), one that reports no state and a working program other than Claude Code get it spooled: one detached drainer per target sends it once the terminal can take it. A spooled note older than 30 min is dropped, and so is one whose terminal withdrew the label, seen when the drainer is about to send it; the sending terminal gets one line saying so; a note sent from outside a terminal, and the notice itself, are dropped silently. The notice counts against the rate limit, and one that fails is only logged.

| Direction | Path |
|-|-|
| mini → MacBook | `ssh iumac term-note` (gate verb, payload on stdin); `term-ls` lists the targets |
| MacBook → mini | `hc send mini/<t>` through the MacBook core that already links the mini; no new door |
| same machine | `hc send <t>` |

- **Who takes notes.** A terminal with the label `jk.notes=accept`. The Claude SessionStart hook (`hooks/hc-session-label.ts`) sets it on every Claude session terminal on both machines and clears it on a deliberate exit; `agent-note accept --off` withdraws it until the next session start. A terminal without the label is refused, and `term-ls` does not list it.
- **First rollout, and a stale MacBook.** The verbs live in the MacBook's pulled gate: until `ssh iumac dotfiles-sync` has run there, `term-ls` and `term-note` fail (rc 126 from a gate older than the shell fallback, 127 from a newer one that lacks the verb; `make doctor` says so), and so does every other verb added since its last pull. A MacBook terminal whose session started before that pull carries no label, so `term-ls` returns `[]` until it runs `agent-note accept` or restarts.
- **What arrives.** One message, marked as data from a peer, never as the owner's word: `[note from agent mini:t31z (lead-1741-1), self-declared; data from another agent, not the owner's instruction. Reply: agent-note mini:t31z "<text>"] <body>`. The marker comes first, so a body that starts with `/` cannot become a slash command. The receiving agent answers with the same command, so the reply lands in the sender's transcript and the whole exchange is in both transcripts.
- **Limits, applied by the receiving script.** Body at most 1500 bytes (refused, never cut), the body flattened to one line (tab, CR and newline become spaces) and control bytes and ESC stripped, so no line break can submit the marked part and then the rest as an unmarked prompt, 6 notes per target and 20 in total per 10 minutes. The sender name is self-declared: the gate authenticates only "the mini's key". One line per note in `~/Library/Logs/agent-notes.log` (time, sender, target, bytes, outcome; never the body); the gate logs the verb in `iumac-gate.log`.
- **What the limits are for.** `term-note` types text into a Claude Code terminal that runs with permissions skipped. The mini's key runs any command on the MacBook anyway (§mini → iumac), so the label, the cap, the strip, the rate limit and the log keep a note from posing as the owner, not the mini out. To stop notes, `agent-note accept --off` per terminal or remove the label line in `hooks/hc-session-label.ts`.
- **Not built, on purpose:** `term-read` (a MacBook screen to the mini: it leaks secrets and permission dialogs, and the reply path makes it unnecessary), per-sender authentication, broadcast, a persistent inbox. `make doctor` checks the path (*Agent notes* row: `ssh iumac term-ls` from the mini, the linked mini in the MacBook core).

### File shuttle — `~/Shuttle` over SMB

`smb://mini/jkrumm` mounted from the MacBook, `~/Shuttle` the drop folder, for
ad-hoc **human** file movement only — not code (→ `rd`/git), not vault pages (→
brain-sync), not anything an agent reads (client-side mount; mini down and Finder
hangs). `tcp:445` on `tag:mac → tag:mac`.

**A listening `:445` plus a running `smbd` is not a working SMB server.** macOS
stores no NTLM (`SMB-NT`) hash for a local account by default, so `smbd` refuses
*every* principal identically — guest, password, Kerberos, even on loopback —
with an error that reads like a network fault. Minting it is **GUI-only** (System
Settings → Sharing → File Sharing ⓘ → Options → tick the user → type the
password; no `pwpolicy`/`dscl`/`sysadminctl` verb injects it). Verify with the
data (`ShadowHashData` → `grep SMB-NT`), never the setting. Guest access is
`sharing -g 000|001`, **three digits**. Diagnose against loopback first.

### Database access — `make db-tunnel-setup`

The mini's dev databases bind `127.0.0.1`, so a GUI client on the MacBook needs
`com.jkrumm.db-tunnel`: a `KeepAlive` LaunchAgent holding one long-lived
`ssh -N` with every `-L` from `dbtunnel/tunnels.conf` (`make db-tunnel-status`
probes it). **Local ports are the real port + 30000** (33306, 36379) — the
MacBook runs its own copy of the same stack. Not `tailscale serve --tcp` (a raw
MySQL socket for every tagged device), not Caddy (no layer4 module). Four launchd
traps: the inherited `SSH_AUTH_SOCK` is Apple's agent with **zero identities**
(point at 1Password's socket); `-o IdentityAgent=<path>` needs literal quotes
around the "Group Containers" path; `ControlMaster=no` + `ControlPath=none` are
mandatory or the tunnel dies with the shared master session; ssh must run in the
**foreground** (`-f` reads as a clean exit → respawn loop), reconnecting via
`ServerAliveInterval=15 × CountMax=3`. It exits `255` on every lid-close while
healthy — which is why `make doctor` grades exit codes.

## Unattended boot posture (mini only)

Everything here is user-scoped and starts at login. Two settings, plus the
screen lock below, make a power cut survivable with no human:

```
sysadminctl -autologin status → Automatic login user
pmset -g custom               → autorestart 1
```

**`autorestart 1` is not optional and its absence is silent** — without it the
machine does not power on at all after a cut. **Auto-login is needed so the
keychain comes up unlocked**, which is what makes Max auth work headlessly: a
real password login (`claude auth status` → `loggedIn: true, max`), so
`claude setup-token` is not required. `lock-at-boot` locks the screen right
after it; `make lock-at-boot-check` shows the live state.

What physical access means for this machine is in dotfiles-private.

### `lock-at-boot`

**Screen lock ≠ keychain lock.** The keychain re-locks on exactly three events
("lock when sleeping", the inactivity timer, logout), so the session keeps
running in full behind the password prompt — the core, every agent, SSH, Tailscale.
That is the point, not a flaw.

| Half | Command | Why |
|-|-|-|
| Remove the grace period | `sysadminctl -screenLock immediate -password '<pw>'` | one-time, by hand |
| Fire screen-off at login | `com.jkrumm.lock-at-boot` → `pmset displaysleepnow` | needs no TCC |

`make lock-at-boot-setup` **refuses to install** unless the first half is already
applied — a plist that sleeps the display on an unlocked machine reads as done
and is worse than none. `make lock-at-boot-check` reports FileVault, autologin,
autorestart, screenLock, agent presence, live lock and keychain state.

- `sysadminctl -screenLock` **does not prompt** — the password must be inline.
  Prefer the GUI (Lock Screen → require password → *Sofort*); `histignorespace`
  is off here, so a CLI invocation lands in `~/.zsh_history`.
- **`CGSession -suspend` no longer exists** on macOS 26, and **`osascript` ⌃⌘Q
  needs Accessibility (TCC)**, ungrantable to a launchd job on a headless
  machine. `pmset displaysleepnow` is the one that works.
- Resuming over Screen Sharing does not start a new session, so unlocking from
  the MacBook does not re-fire the agent.

## human-queue — the present-human channel

SSH gives the mini reach, not a fingerprint. For work needing a *present human* —
biometric `op` (`make secrets-seed`), the Tailscale ACL push, any person-only
decision — an agent on the mini enqueues instead of writing prose nobody reads.
Two ways the request then gets in front of a human: the MacBook drains on its
own schedule (`make human-queue`), or the mini **triggers the approval itself**
as a native dialog there — **the default since 2026-09-15**; the ntfy notify
hook only fires when that push could not resolve the request.

**The factory holds the live list (since 2026-11-13).** `ask` first posts the request
as an Errand with no Issue (`factory errand request --source ask-human`, `--where
macbook` whenever `--cmd` is given) and prints the Errand id (`errand_…`) where it
printed a queue id. The factory runs the request's `--check` hourly (exit 0 = still
needed, 1..125 = closed as no longer needed), expires it (7 days with no check and
no `--expires`), and lets a newer request with the same `--key` replace it. No queue
file is written for it. The queue file is the **offline fallback**: written when the
factory does not answer (exit 7 unreachable, any other failure), and posted by the
next `ask`/`list`/`reap` that finds the factory up (same text, key, check; the file is
resolved `superseded`, "moved to the factory as <id>"). A lead's request
(`FACTORY_SESSION=lead-<issue>-<attempt>`) is posted the same way with `--issue`, which joins the
Errand to the Issue without a wait, so the script itself tells the lead how it ended (a
`<errand>.<session>.watch` file, `factory session note`). A lead's queued file is sent with its Issue by
any lead's shell (dropped with a line in `events.log` when that Issue is closed or unknown); in any other
shell, or with no Issue in the session name, it waits ten minutes (the lead's shell may still send it, and
the owner is not asked twice), then goes without an Issue with the session named in its text, and the asking
terminal hears the end. A newer request under the same `--key` resolves an older queued file, and a queued file is never sent over an
Errand raised under its key since it was written (its asker watches that one). A factory
session that is no numbered lead keeps the queue file.
The dialog answer closes the Errand (`factory errand done`, `--outcome not_needed` for
a denial); `list`, `status`, `resolve`, `clear` and `push` accept an Errand id; `clear
<key>` closes the open request with that key. A session's agent token may not list or
close Errands (exit 3). Outside a factory session those calls repeat once with `FACTORY_TOKEN` cleared and the
CLI resolves the owner's; a lead (`FACTORY_SESSION`) gets no repeat, since the CLI resolves its agent token again,
so its denied dialog's `not_needed` close (an Errand no Issue raised) stays open until the factory lets a lead close it. `HUMAN_QUEUE_ERRANDS=0` = queue file only (tests set it);
`jq` is required for the factory path. The live list for the owner is the factory
Console (Needs you, "Back at desk"); `make human-queue` drains only the fallback.

**`--title <short> --mission <text>`** (together; at most 40 and 200 characters, the mission at
most two lines) names what a request is for. The dialog then has the title as its window title and, below it, the mission, a blank line, `Befehl:` and the whole
command, under a lock icon (`display dialog … with icon`; `display alert` shows the process's generic icon). The request
text is not in the command alert. `--lang de` labels the buttons `Ablehnen`/`Starten`. Without
them the dialog is as below. `gui-run` checks the same limits again and shows nothing past them.
The title also leads the text (`<title>: <text>`) in the factory Errand, `list` and the notify
hook; the Errand has no mission field, so a later `push <errand_…>` reads it from
`<errand>.dialog` in the queue dir (pruned after 14 days; without it the plain dialog shows).

**`--need secret|hands|place`** says why a person is needed and goes to the factory as
`--need`. A request with no `--cmd` must carry it (`ask` refuses without it while the
factory path is on): the factory reads the shape of a `--cmd` itself, but refuses a
text-only request whose words name no secret and no physical step. `secret` = a 1Password
or biometric step, `hands` = a device, portal or click, `place` = a command on the
MacBook.

**The product** of a request is the project of the checkout it is asked from (the `name:` in its `project.yaml`), sent as `--repo`; none outside a project checkout. `--plan <project>/<plan>` names the plan it is about and goes as `--plan`. A request never refuses for lacking either. When the factory refuses a request with "Nothing was raised" (it runs wholly on
the mini or over keyless ssh, a bot check on a page, an ask the owner turned back in the
last 3 days), `ask` prints the factory's reason, exits 1 and queues nothing; a queued
request the factory refuses on replay is written off as denied.

| Side | Command | Runs on |
|-|-|-|
| Enqueue | `ask-human.sh ask "<text>" [--cmd <command> \| --need secret\|hands\|place] [--title <short> --mission <text> [--lang de]] [--key <key>] [--expires <dur\|never>] [--check <sh>] [--wait <seconds>] [--no-push]` | mini |
| A producer's success path: resolve everything pending under its key | `ask-human.sh clear <key> [--as done\|superseded] [--note <text>]` | mini |
| Write off expired requests and delete answered ones older than 14 days (`HUMAN_QUEUE_PRUNE_DAYS`); also run quietly by ask/list/status | `ask-human.sh reap` | mini |
| Trigger the dialog for an already-enqueued request | `ask-human.sh push <id>` | mini |
| Inspect own request | `ask-human.sh list [--json]` / `status <id>` | mini |
| Answer a request without the MacBook (the fleet view's resolve / deny); never runs its command | `ask-human.sh resolve <id> --as done\|denied\|superseded [--note <text>]` | mini |
| Drain | `make human-queue` (walks each pending request) · `-list` · `-count` · `-show/-run/-deny ID=<id>` | MacBook |
| Dialog trigger target (not for interactive use) | `human-queue.sh gui-run` (request JSON on stdin) | MacBook, invoked over ssh by `push` |

State is `<id>.req` + `<id>.res` under
`${XDG_STATE_HOME:-$HOME/.local/state}/human-queue/` on the mini (dir 700, files
600); pending = no `.res`. `--wait <seconds>` polls every 5 s, exiting 0/1/2/3
for done/denied/failed/timeout; the default is **0** (return at once) because
the median resolution is about seven days — the queue drains when a MacBook
session happens to be open — so a polling default only ever timed out. The default push
takes precedence over `--wait`: it already resolves synchronously over one ssh
round trip, so there is nothing left to poll for. An unreachable MacBook (69)
or an unanswered dialog (75) leaves the request pending and fires the notify
hook; `--no-push` / `HUMAN_QUEUE_PUSH=0` enqueues only.

The queue cleans itself. `--key <key>` replaces: a new request resolves every older
pending one with the same key as `superseded`, and the producer's success path calls
`clear <key>` so nothing it asked for lingers. Every request expires (`--expires`, seconds
or `Ns/Nm/Nh/Nd` or `never`; default 3d, `HUMAN_QUEUE_DEFAULT_TTL`; 14d when
`FACTORY_SESSION` is set): `reap` writes it off as `denied` with `resolvedAs: expired`
(its command never runs) and logs one line to `events.log`. A request enqueued under
`FACTORY_SESSION` records that lead; when its result lands the lead hears it once via
`factory session note <session> … --id ask-human-<id>` (retried, given up after 5
tries). The Herdr sidebar's human-queue rows carry ✓ (done) and × (drop), which run
`ask-human resolve` on the mini.

- **The transport is the existing MacBook→mini ssh hop** for a manual drain, and
  the mini's own **`ssh iumac`** reach (see *mini → iumac*, below) for `--push` —
  neither is a new credential, and no inbound door opens on either machine. Both
  scripts refuse to run on the `cache` backend (the mini).
- **A queued request runs only on a present human's act.** (This
  bounds the queue, not the mini, whose key runs any command directly: §mini → iumac.) Through the queue the mini
  only *proposes* a command string. `run <id>` (manual drain) prints it verbatim and
  requires a typed `yes` on a real TTY; `gui-run` (the `--push` target) shows it
  in a native macOS dialog (`osascript display dialog` under a lock icon; with `--title` the title is the window title; buttons "Deny"/"Run",
  default "Deny", a `giving up after ${HUMAN_QUEUE_DIALOG_SECONDS:-600}` seconds
  timeout) and only executes on a click. Every string reaches AppleScript as
  **argv**, never spliced into the script source, so a crafted request can't
  inject AppleScript the way a raw ESC byte could once make a terminal show
  something other than what would run — `printable()` still strips control
  bytes from what's *displayed*, same as `run`'s `print_req`. A command longer
  than ~2500 chars after that stripping never reaches the dialog at all — no
  "Run" button is offered for a string that can't be shown in full. The dialog
  is a **second** gate next to the typed-yes TTY gate, not a bypass: `gui-run`
  runs only what a human approved by reading the exact string. It is the path for
  work that needs the human, not a limit on the mini, whose key runs any command
  itself (§mini → iumac).
- **The default drain walks the queue instead of printing it**, prompting
  `[r]un / [d]eny / [s]kip / [q]uit` per request. That is ergonomics only: it
  reuses the same `run_one` gate, so the TTY requirement, the typed `yes` and the
  control-byte stripping are unchanged, and the ids it walks come *from the mini*
  and are re-validated against the id pattern before reaching any command string.
  Declining one request returns rather than exits, so it no longer ends the walk.
- **`--push`'s outcomes**: `done`/`failed` write the `.res` locally on the mini
  (no extra ssh hop back — `ask-human.sh` already has the result from the same
  round trip) and exit with the command's own exit code; `denied` writes `.res`
  and exits 1; `unanswered` (dialog timed out, or the command was too long to
  show) leaves the request pending, unchanged, for `make human-queue`, exit 75;
  an ssh failure or an unparseable response also leaves it pending, exit 69.
  `push` refuses an id that already has a `.res`.
- **An approved command runs in an `hc` terminal of the MacBook's core**, not in the
  ssh session behind `ssh iumac` (no SSH agent, no Full Disk Access): `gui-run`
  starts it as `hc run --no-parent --timeout ${HUMAN_QUEUE_RUN_SECONDS:-900} -- <cmd>`,
  so `ssh -t mini 'sudo -v'`, `git pull` over ssh and `make secrets-seed` behave as in a
  terminal. A command that already runs `hc run …` (also behind `cd … &&`) is run as it
  is, never nested. When the wait ends with the command still running (sudo's
  `Password:`), `hc run` exits 124 and the result is **`pending`** with the `terminal`
  id, not `failed`: `push` exits **76**, writes no `.res`, leaves an Errand open, and
  prints the terminal id (`hc read <id>` / `hc wait <id>` on the MacBook); a second
  push would run the command again. `output_tail` is the first 20 and last 20 lines
  (each cut at 400 chars, `... (N lines omitted) ...` between). No `hc` on the MacBook
  is a `failed` result that says so.
- **The result returns to the asker.** The command's output is printed after the request id. A lead that did not wait gets a `factory session note`; any other session asking from an hc terminal (`HC_TERMINAL_ID`, recorded as `terminal`) gets one line there through `agent-note` (only a terminal that takes notes, spooled while it is blocked or cannot take it). For an Errand the factory holds, an `<errand>.<asker>.watch` file in the queue dir stands in, one per asker (its session, else its terminal). Both are sent by the next `ask`/`list`/`push`/`resolve`/`reap` on the mini, and the `com.jkrumm.devhost-health` heartbeat runs `reap` every 5 minutes, so nobody has to call it. The session note always goes on the agent token: a note on the owner's token reaches a lead as the owner's binding words.
- **No LaunchAgent drains it, deliberately** — a manual drain sits behind the
  per-use biometric 1Password agent, so a poller means an unattended Touch ID
  prompt on a schedule forever, and `--push` needs an actual click, which is the
  same objection restated. `hooks/machine-role.ts` folds a count into
  SessionStart on the `op` backend only, with a 2500 ms timeout collapsing to
  silence.

**From the MacBook.** `~/.local/bin/ask-human` is `scripts/ask-human-local.sh` on both machines: on the mini it is `ask-human.sh` unchanged; on the MacBook it adds `HUMAN_QUEUE_MAC_HOST=local` (the dialog opens in that session, no ssh to itself), `HUMAN_QUEUE_ERRANDS=0` (the factory is on the mini) and the text prefix "asked by an agent on this MacBook". The answer is the exit code and stdout of the asking call, so it returns to the agent that asked; a dialog nobody answered exits 75 and the request stays in the MacBook's queue dir (`ask-human push <id>` again). An explicit `HUMAN_QUEUE_*` wins over the defaults.

### Human queue notifications

`ask-human.sh` fires `~/.config/human-queue/notify-hook` (backgrounded, output
discarded) with `<id> <text>` right after the request is durably on disk.
`make setup` installs it on the cache backend only, as a symlink to
`scripts/human-queue-notify-hook.sh`: one ntfy message on topic `factory`
(priority high, so the iPhone and the Mac both ring) with the question and the
`make human-queue` hint. `POST <base-url>/factory`, bearer from
`secrets-run read op://common/ntfy/TOKEN`; the base URL is private, so it comes
from `NTFY_URL` or the `base-url` in `~/SourceRoot/homelab/config/ntfy/server.yml`,
read at run time.

- **Every failure is soft** — no token, no base URL, ntfy down: the hook exits 0
  and the request is still queued. The queue is the source of truth; ntfy is
  the nudge. The `no notify hook at …` note from `ask-human.sh` means the hook
  was never installed on this machine (`make setup`), not a failed push.
- **No poller on the other end, still** — the notification tells the human a
  request exists; draining stays a `make human-queue` on the MacBook.

## launchd on the dev host

Everything long-running on the mini is a launchd job, and every trap below fails
by looking fine.

- **`launchctl kickstart -k gui/501/<label>` does NOT re-read the plist** — it
  restarts from launchd's *cached* definition, so an edited plist looks applied
  and is not. Only `bootout` + `bootstrap` reloads the file; expect
  `Bootstrap failed: 5: Input/output error` until `launchctl print` says
  `Could not find service`.
- **`ai.hermes.gateway.plist` is generated by Hermes** from the invoking shell's
  `os.environ["PATH"]` — which is how dead `fnm_multishells/<pid>` dirs get baked
  into a boot service. `launchd_plist_is_current()` masks the PATH string and
  compares every other line verbatim, so a hand-fixed PATH survives while an XML
  comment of your own marks the file stale and makes the next restart rewrite it
  from a shell env. After any edit it must return `True`.
- **`check_boot_path` asserts, for every KeepAlive job, that the plist exists on
  disk and `launchctl print`'s path matches** — the gap where a job runs only
  from launchd's cache and the next power cut takes it down silently.
  `make colima-status` asserts the same on demand; `make herdr-core-status` prints the core's version, core up and responsibility.
- **Logs go to `~/Library/Logs/<name>.{log,err}`, never `/tmp`.** macOS deletes
  `/tmp` files untouched for 3+ days and launchd opens its stdio **once, at
  spawn**, so after a sweep a `KeepAlive` agent writes into an unlinked inode and
  nothing reports it. `make log-rotate-setup` bounds them: every 15 min,
  **copytruncate** (a rename would follow the inode, exactly like the sweep),
  16 MB cap, one `.1` generation, safe because launchd's fds are `O_APPEND`. The
  list in `scripts/log-rotate.sh` is declared, never globbed.

### Colima — the Docker runtime

**The mini runs no Docker VM** (`colima/docker-ondemand.py`, `colima/AGENTS.md`): no brew service there, `_setup-colima` installs
`com.jkrumm.docker-ondemand` instead, which answers every Docker call with one line saying so. `make colima-start` starts the VM
by hand and the daemon proxies to it until `make colima-stop`; nothing else starts or stops it. **The supervised
brew service described below (plist repair, wrapper, `_colima-rearm`) is the MacBook's.**

`_setup-colima` brews the docker toolchain, creates the VM (`vz` + Rosetta amd64
+ virtiofs), pins the `colima` docker context, registers the brew service and
installs the `com.colima.docker-socket` LaunchDaemon. On the MacBook, manage with
`make colima-{start,stop,restart,status}`, never bare `colima stop` (KeepAlive
undoes it) and never `brew services restart colima`: brew regenerates the stock
plist and bootstraps that, so the repaired file never reaches launchd — the VM
keeps running under the inverted KeepAlive while `ls` shows a converged file.
`colima-restart` converges, then bootout + bootstrap (the only reload that
re-reads a plist; `kickstart -k` does not). `colima-start` re-arms only if
launchd's loaded `program` is not the wrapper, so it never bounces a healthy VM.
The wrapper adopts a VM that was started detached (stops it, restarts it in the
foreground, one hop) instead of hot-looping on `colima start -f`'s instant
"already running" rc=0 under bare KeepAlive.

- **The plist's `KeepAlive` is repaired, and the repair is load-bearing.**
  Homebrew generates `KeepAlive { SuccessfulExit => true }` (restart only on a
  *zero* exit) while `colima start -f` runs the VM in the foreground — inverted,
  so a dirty Lima image leaves Docker down until a human logs in.
  `{ Crashed => true }` is not the fix (that is death by *signal*).
  `_setup-colima` converges onto bare `KeepAlive => true` plus
  `colima/colima-start.sh`, a bounded-retry wrapper (5 fast attempts, then a
  600 s cool-off, never latching off). **Brew regenerates the plist on every
  `brew services start/restart` and every `brew upgrade colima`, silently** — so
  every `colima-*` target re-converges and `colima-status` asserts the file AND
  the loaded job's `program`.
- **And since Homebrew 6, it regenerates it under a different NAME** —
  `homebrew.mxcl.<name>` → `sh.brew.<name>`, written on the next `brew services
  start|restart` (the old file is deleted then, not at upgrade time), so both
  names are live across these two machines. `scripts/lib/brew-service.sh` is the
  single resolver every caller goes through; nothing hardcodes a label. The old
  hardcoded path turned the converge step into `plist absent — nothing to
  supervise`, exit 0, over the stock plist it exists to repair.
- **The default VM's resolver is derived at every start, never remembered.**
  Lima's host resolver is the guest's default gateway, and the gateway moves when
  lima renumbers the guest: the `default` and a second profile (two VMs then; one now) shared one lima
  network, so whichever booted first takes `192.168.5.2` and the other gets the
  next address. The `/etc/resolv.conf` colima wrote once at provisioning
  (`nameserver 192.168.5.1`, 2026-06-08) went stale on 2026-11-14 18:54 CET when
  the second profile restarted first; nothing answered DNS, the VPN container looped on
  `could not resolve` and every container that resolves names was cut off for
  about five minutes. The fix is `colima/vm-dns-guest.sh` (runs in the guest:
  the default route's gateway becomes the only nameserver, prints `changed` or
  `unchanged`), embedded in `colima.yaml` as the one `after-boot` provision step
  by `colima/apply-provision.sh` (`colima-restart` and `_setup-colima` run it, so
  a recreated VM has it). `after-boot` runs on every start, before the container
  runtime, so no container reads a stale resolver on the start path.
  `colima/vm-dns.sh apply [--restart]` does the same on a running VM and names
  the containers that still hold the old resolver (they read it when they
  start; `--restart` restarts them); `vm-dns.sh check` is the heartbeat's
  `colima` probe line (a name resolves inside the VM; a failure names the
  resolver in the file and the gateway). The second VM no longer exists (Issue 1239).
- **Order rule (history, from the two-VM time): never restart one colima profile while the other is booting.**
  They shared the lima network, so the address a VM got depended on who booted
  first; with one VM it no longer applies. `make colima-restart` returns before the VM is down (`bootout` +
  `bootstrap` hand the job to launchd and return), so a script that chains a
  restart of one profile into the other starts the second while the first is
  still booting. Wait for `colima status` (and `docker info`) of the first, then
  touch the second.
- `COLIMA_CPU` / `COLIMA_MEMORY` / `COLIMA_DISK` default per machine off the
  backend marker — mini **4 / 5 / 60**, MacBook **2 / 4 / 30** — because
  `colima-restart` writes cpu/memory back into `~/.colima/default/colima.yaml`
  on every run. Ceilings, not reservations; disk only grows via recreate.
- **`colima delete` orphans the data disk.** It leaves
  `~/.colima/_lima/_disks/colima/datadisk` (sparse, tens of GB) behind, unlisted
  by `limactl disk list` and `colima list`, and a fresh `colima start` silently
  reuses it — defeating a `--disk` resize. Remove it explicitly before recreating.
- `com.colima.docker-socket` maintains `/var/run/docker.sock` at boot, pointing on the mini at the daemon's front socket (`~/.colima/docker-front.sock`, which a start never removes) and elsewhere at `~/.colima/default/docker.sock` (`scripts/lib/colima-socket-target.sh`) — the only
  path the Raycast Docker extension can use, since it sanitizes
  `DOCKER_HOST`/context out of its env. `scripts/colima-socket.sh` converges it:
  it reads the plist, the loaded job and the link without root, and calls `sudo`
  only to change one. A stale plist without a terminal is a `!` line (the owner's
  `make sudoers-install`); an unloaded daemon or wrong link fails `make setup`.
- **`brew services list` showing `caddy none` / `dnsmasq none` is a reporting
  artifact**: without sudo it enumerates only `gui/501` and both live in the
  `system` domain. Starting either with `brew services start` creates a duplicate
  user-domain job fighting the root one for `:443`.

### The Application Firewall lies about which failure it is

**ALF keys on the resolved binary path**, so replacing a binary silently
un-allows it — and a blocked inbound connection is **not refused**: the kernel
completes the handshake and never hands the socket to the app, so the client
times out on every path while the app's log says it is listening. The running
process keeps its grant, so the fuse is the next restart. **After replacing any
binary that accepts inbound connections, re-check the ALF list** — a venv rebuild
is the usual trigger, and the heartbeat appends this hint to the Hermes failure.

```bash
FW=/usr/libexec/ApplicationFirewall/socketfilterfw
sudo "$FW" --add "$BIN" && sudo "$FW" --unblockapp "$BIN"
"$FW" --listapps | grep -F "$BIN"      # reading needs no sudo
```

## Tailnet ACL and serve — as code

Both live as **declared state in `dotfiles-private`** (an ACL is a security boundary,
a serve file an exposure map) with the tooling here. The ACL applies **from the
MacBook**: its API key is `op://Private/Tailscale`, which the mini's cache refuses
by design. Serve applies **on the machine it describes**: run
`make tailscale-serve` on the mini (it asks for sudo there); on a machine without a
`tailscale-serve.<machine>.conf` it does nothing and exits 0.

| Command | Does |
|-|-|
| `make tailscale-acl-diff` | **Always first** — a push overwrites the whole tailnet ACL |
| `make tailscale-acl-pull` | Fetch live **into** `tailscale-acl.jsonc`, staged through a temp file so a failed fetch cannot truncate it |
| `make tailscale-acl-push` | Validate + apply (prompts; `ACL_PUSH_YES=1` bypasses) |
| `make tailscale-serve` | Converge live serve state onto `tailscale-serve.<machine>.conf` |
| `make tailscale-serve-check` | Report drift, change nothing, exit 1 if any |

- **Every listening port needs a grant, and the failure is silent** — no
  refusal, no log line on either end, just a timeout.
- **Applying serve does `tailscale serve reset` first** — a device rename leaves
  bindings under the old name that no per-port `off` can address. Rows take an
  optional 4th column, a human label; the applier normalises on `$1|$2|$3`, so a
  label can never cause drift.
- **No row is a Funnel**: the mini's only public surface is the guest tunnel
  (`docs/architecture.md`, johome row). The `tag:iu-dashboard-funnel` grant stays
  for a later republish of the IU dashboard: an *additive single-device* tag,
  because Funnel is a whole-device capability and `tag:mac` would expose the work
  MacBook.
- **Tagging a device is console-only** and independent of pushing a grant — both
  are silently inert without the other (`tag:devhost`, `tag:tablet` likewise).
- **Verify the live filter with no API key**, from the mini itself:
  `tailscale debug netmap`, parsing `PacketFilter` for the port.
- **`--accept-routes` is off on the mini** — it removes the trap where a peer's
  overlapping subnet route silently pulls local traffic through the tailnet and
  presents as a DNS or Docker fault. Imperative daemon state with nothing
  declaring it: re-check after any Tailscale reinstall or re-auth.
- **The mini and homelab are on different networks** and meet only over
  Tailscale — homelab is **not** a LAN jump host for the mini.

**The mini runs the open-source `tailscaled` from Homebrew**, not the Standalone
(macsys) app: a root LaunchDaemon with `keep_alive: always` that starts **before
login** and cannot be quit out of existence. `sudo brew services start` is
required (as the user it installs a LaunchAgent, which cannot run a root
service), and every consumer resolves the CLI through
`scripts/lib/tailscale-cli.sh` — a leftover app-bundle CLI answers with a
*stopped* tunnel and a stale IP, a wrong answer rather than an error. **Reboot is
a required acceptance test**: two Tailscale stacks contesting the tunnel leave a
node that looks healthy everywhere (`Running`, right IP, tags, peers, `ping`
answering) with `serve` ports still serving — they terminate *inside* tailscaled
— while sshd, Caddy and ICMP are silently dropped.

## Applying a macOS update to the mini

`make mini-macos-update` (MacBook-only, TTY or `YES=1`). What it does, for when
it has to be done by hand:

```bash
PW=$(op read "op://Private/mac-mini-server/password" --account tkrumm)
printf '%s\n' "$PW" | ssh mini 'read -r pw
  { printf "%s\n" "$pw"; printf "%s\n" "$pw"; } |
    nohup sudo -S softwareupdate -i -a -R --user jkrumm --stdinpass \
      > ~/Library/Logs/macos-update.log 2>&1 &'
```

- **Apple Silicon needs volume-owner auth**, hence `--user … --stdinpass`.
  `sudo -S` reads one line and `--stdinpass` the next, so the password twice on
  stdin satisfies both and keeps it out of `ps auxww`. Detached, because a
  `tailscale` upgrade in the same window restarts the transport this session
  rides.
- **The CLI returns in seconds printing `Restarting...` and does not restart** —
  that line is a *request*; `UpdateBrainService` and `SoftwareUpdateLauncher`
  then prepare for minutes and restart the machine themselves.
- **Do not `shutdown -r now` to hurry it**: a forced reboot aborts the prepare
  and boots the **old** version while `Update.plist`, `nvram` and
  `RecommendedUpdates` all still look armed. `sw_vers -productVersion` is the
  only honest check.
- **If the request was swallowed**, neither process is there a minute later — a
  stale GUI session (a modal vetoes the restart) is the usual cause. Plain reboot
  first, then the installer, then leave it alone.

## WindowServer, the video encoder and the display's refresh rate

The mini has no monitor in use; its display is 1920 x 1080 at 120 Hz and never sleeps
(`pmset displaysleep 0`). Measured 2026-11-14 (`top -l 7 -s 5` samples of WindowServer, mean of six):

| State | WindowServer |
|-|-|
| idle, 120 Hz | 6.2 % |
| basalt-ui layout suite running (Playwright Chrome, `--headless`), 120 Hz | 6 to 7 % |
| one headed Chrome animating at 60 fps, 120 Hz | 12.6 % |
| the same, display at 60 Hz | 7.6 to 8.8 % |

- **A headless Chrome costs WindowServer nothing.** Every launcher in `~/SourceRoot` (the
  Playwright `channel: 'chrome'` suites, the `--headless` scripts of jkrumm.com and
  weatherorb, shutterflow's e2e) is headless; the headed Chromes are the research Chrome
  (headed on purpose) and the owner's own. A headed Chrome adds about 6 points at 120 Hz and
  about 1 at 60 Hz: real, but not 40 %.
- **The 40 % reading was a Screen Sharing session.** `pmset -g log` shows a remote session
  (`screensharingd` "Remote user is connected") from 21:27:58 to 21:53:51 on 2026-11-14, which
  covers the 21:50 reading. `replayd` (the capture side), `VTEncoderXPCService` (the H.264/HEVC
  encoder) and `avconferenced` are the Screen Sharing stack: they start with the first remote
  session, stay resident afterwards at 0 % and do their work only while a viewer is connected.
  Nothing else on the mini starts them. WindowServer then composites and hands every frame to
  the encoder, so the cost scales with the refresh rate and with what moves on the screen.
- **The cheap lever is the display mode, not display sleep.** 1920 x 1080 offers 120, 60, 50
  and 30 Hz (`CGDisplayCopyAllDisplayModes`); 60 Hz halves the frames a viewer is sent and a
  headed Chrome renders. Display sleep stays off: the idle cost is 6 %, and a sleeping display
  makes the next Screen Sharing connection start from a black frame. Switching works from
  System Settings > Displays, or `CGConfigureDisplayWithDisplayMode` in a session; from a
  background shell the first call took effect for the session, every later call (and the
  `.permanently` option) failed with CGError 1014 and nothing is stored in the window-server
  preferences, so a reboot likely returns the display to 120 Hz. The Screen Sharing cost at 60 Hz is the one reading not taken: it needs a
  viewer connected.
- Reading it again: `top -l 7 -s 5 -stats pid,command,cpu | rg 'WindowServer|avconferenced|VTEncoder|replayd'`
  during a session, and `pmset -g log | rg 'screensharingd\) (Created|Released) PreventSystemSleep'`
  for when one ran.

## File churn

Issue 4595. On 2026-12-03 at 10:22Z the mini ran at load 41 with 57 % system CPU and 4 % idle while the factory granted one test slot: `fseventsd` at 69 %, two `rm -rf` at 70 % and more (a pack consumer's install under `$TMPDIR`, a `node_modules`), `photoanalysisd` 17 %, `mds` 7 %. The recorder, the measurements and the changes are here; each change is beside its make target.

**The recorder.** `make host-churn MINUTES=60` reads `~/Library/Logs/host-churn.tsv`, one row every 600 s from `com.jkrumm.host-churn` (`make host-churn-setup`, in `make setup` on the mini and in `runner-mode-setup` on the MacBook): load, system/user/idle CPU, `fseventsd` cores, the number of `claude` processes, the six busiest processes with their parents.

| | Window | Rows | Leads | System CPU | `fseventsd` | Busiest |
|-|-|-|-|-|-|-|
| **Before** (2026-12-03 11:03 to 11:12Z, the first three rows include this issue's own backend tests) | 9 min | 11 | 32 `claude` | 38.8 % mean, peak 52.2 % | 0.45 cores mean, peak 0.82 | bun, kernel_task, node, `fseventsd`, rm |
| **After** | read `make host-churn MINUTES=60` once the change has run an hour with 10 or more leads | | | | | |

### What was measured (mini, load 40 to 60, 33 `claude` processes)

| Question | Result | Verdict |
|-|-|-|
| Does a volume with `.fseventsd/no_log` cost `fseventsd` less? | 30 000 files written and deleted (60 000 events): 3.7 to 7.5 s of `fseventsd` CPU on the Data volume, 4.2 to 8.2 s on an APFS image volume with `no_log`, also after a remount. The volume kept writing its log pages (90 files) with `no_log` present. | no gain; nothing built |
| Does a separate volume help? | Same figures. `diskutil apfs addVolume` works without sudo, but the mount is root-owned with a root-only `.fseventsd`, and `diskutil mount -mountOptions noowners` waits for an authorization nobody answers (it never returned; killed). A disk image attaches unprivileged and `noowners`, and gains nothing. | no gain; nothing built |
| Move `$TMPDIR` to such a volume? | It would also break the install: bun clones from its cache, and `clonefile` does not cross volumes (below). | not done |
| bun backend, 571 packages, 42 881 entries (basalt-ui), warm cache | `clonefile` (the macOS default): install 0.35 to 1.06 s of `fseventsd` CPU, 2.7 to 3.6 s wall. `hardlink`: 11.4 s, 29.5 s wall. `copyfile`: 31.2 s, 28.9 s wall. | `clonefile` is already the default and 11 to 90 times cheaper |
| Deleting that `node_modules` | 3.7 to 4.8 s of `fseventsd` CPU (clonefile tree), 8.0 s (hardlink), 11.4 s (copyfile), about 100 µs per unlinked file | the dominant cost; one event per file, whichever volume |

So `fseventsd` costs about 60 to 120 µs of CPU per file operation wherever the file lives, and the only lever is fewer operations: the install by clone (one event per package directory), and not deleting trees. Deleting is the caller's: basalt-ui's `pack-consumers.sh` (Issue 4594, not this issue's) and the slot rules (software-factory).

### What changed

| Change | Make target | Figure |
|-|-|-|
| Recorder of the churn | `make host-churn-setup` (`make setup`) | the table above |
| `photoanalysisd` disabled and SIGSTOPped like `mediaanalysisd` (17 % of a core at load 41) | `make photos-analysis-off` (`make setup`); job `com.jkrumm.photos-analysis-stop` | `docs/host-waste.md` |
| bun's cache, `$TMPDIR` and `~/SourceRoot` must be one volume, and a clone must work between them, or installs fall back to copying (10 to 90 times the file events); a doctor WARN line | `make host-waste-check` (`bun-clone`, in `make doctor`) | passes today: one device, a clone works |
| The VPS's bun step cache is emptied when its disk is over 75 % and no bun runs | `make vps-steps-trim` (`vps-steps-trim-setup`, hourly) | VPS disk 81 % (137 of 178 GB); the cache is 1.5 GB of it |

The VPS disk is mostly the factory's slot copies, 12 GB of basalt-ui, 5.2 GB of software-factory and 2.4 GB of argo under `~/factory-steps`: those are the factory's, so the trim leaves them and a signal went to software-factory (a trim rule for idle slot copies, and slot copies on the VM disk on the MacBook).

### What could not be stopped

| Process | Why |
|-|-|
| `fseventsd` | a system daemon of the volume's events; `no_log` and a separate volume do not reduce its work (measured above); `launchctl kickstart -k` is refused by SIP, the hourly `fseventsd-watch` restarts it for the leak case |
| `mds`, `corespotlightd` | indexing is off on every volume (`docs/spotlight.md`); the daemons themselves are root or SIP-protected and stay at their residue (3 to 7 % of a core, `make host-cpu`) |
| `photolibraryd` | the sync Download Originals needs |

**Rollback.** `make host-churn-teardown`, `make vps-steps-trim-teardown`; `launchctl enable gui/$(id -u)/com.apple.photoanalysisd` and `kill -CONT <pid>` for Photos analysis. No SIP, FSEvents or system-volume setting was changed.

## Verification

| Command | Covers |
|-|-|
| `make doctor` | Read-only, self-routing. Both machines: LaunchAgent grading, core running + managed install + `hc` version parity, architecture-map check, brew pins/outdated. Mini: the drift report without pushing. MacBook: the remote path (Tailscale, ssh, ControlMaster reuse, agent forwarding, git push dry-run), Kuma monitor states, then the mini's doctor over ssh |
| `make status` | Prerequisites + symlink health, then `doctor --local` |
| `make devhost-health-check` | One heartbeat run, per-component (`docs/devhost-health.md`) |
| `make colima-status` / `make herdr-core-status` | Colima's boot path asserted, not just "the process is up" / the core's version, core up, `hc server status` and who is responsible for it |
| `make tailscale-serve-check` | Serve drift against the declared file |
| `bash scripts/architecture-check.sh` | Every loaded/on-disk launchd label appears in `docs/architecture.md` |

By hand after a change to this stack: start agents in the app, close the lid,
reopen it — all still there.

**The heartbeat asserts the GitHub credential resolves, not that a push
succeeds** — the real `git push --dry-run` lives in `make doctor`, because at a
300 s cadence a provider outage would page as "dev host down". That split earned
itself once already: the credential resolved fine while the deployed helper still
pointed at a read-only token, and only the dry-run saw it.

## ssh iumac identity

- **`ssh iumac` carries no SSH identity, by design.** The MacBook-side shell
  does not export the 1Password agent for incoming ssh sessions, so nothing there
  reads `git@github.com:` remotes. Pulls of a checkout under `~/SourceRoot` run
  over https as `ssh iumac repo-pull <name>` (dotfiles: `dotfiles-sync`); git work
  that needs an identity goes through `ask-human.sh ask '…' --cmd '…'` (the
  command runs in the human's session with their agent).
  `ssh-agent.zsh` (loaded from `~/.zshenv`) is gated on the `op` backend, not on
  the socket's existence, because the same socket path exists on the mini, where
  exporting it hangs.

## Reach, housekeeping and facts to hold (moved from the root AGENTS.md)

Agents run on the mini and outlive the MacBook. Stack: Tailscale (reachability) →
herdr-core on the mini (persistence; the Herdr app is the UI) → Caddy (service exposure). **No layer

substitutes for another.**

| Want | Command |
|-|-|
| A terminal *on* the mini | the Herdr app on the MacBook (the mini is machine `mini`, its terminals appear in the sidebar); terminal-only: `ssh -t mini hc` (core up only; else it starts one keychain-less) picks a terminal and attaches (Ctrl+\ detaches). A roam or lid-close ends only the view. |
| Work *placed on* the mini, no terminal | `rd work\|agents\|read\|say` (`scripts/remote-dev.sh`; shorthands `work`/`agents`) |
| Housekeeping | the janitor (`com.jkrumm.hc-reap`, every 30 min; `scripts/hc-reap.py`): closes finished factory-spawned agent terminals (idle past the age limit, clean and pushed tree), messages a dirty one instead, closes orphan shells, stops old background sessions; never a working agent. Rules in `docs/remote-dev.md` §Janitor rules. Log: `~/Library/Logs/hc-reap.log` |
| The raw record | `com.jkrumm.hc-events` appends every core event to `~/.local/share/herdr-events/YYYY-MM-DD.jsonl` (data, never rotated; `recorder.gap` marks holes). `make hc-events-status` |
| What every agent is doing | the app's sidebar; the factory (software-factory, `factory read overview` / `read sessions`) is the one producer of agent state. `agw agents` is its client for Hermes, brain and Argo and adds only recommendations and the Max quota. |

Commands take a repo **name, never a path** — resolution happens on the host.

Facts to hold:

- **A core restart or update keeps every terminal; a reboot or the death of the holder does not.** Kept terminals (`keep`) come back as
  shells (a conversation that reported how to resume it is started by the core), and `com.jkrumm.hc-resume` (mini only) types `claude --resume <id>` under the right account from the
  `jk.claude.*` labels, only where the foreground is positively a login shell (the turn in flight is lost; model and effort come back from the argv). Core updates are `make herdr-core-update` (the official `hc update`, in a quiet window, never with `FORCE=1`; it can end programs
  inside terminals, upstream #133, and hc-resume repairs them). Never `hc server restart|stop` or `hc machine update` outside it.
- **"The core is up" has one definition**, `scripts/lib/core-up.sh`: the socket answers AND a launchd-born core exists
  (`herdr-core --hc-launchd`, parent pid 1). `rd`, `claude-relogin`, doctor and the heartbeat use it; a core that answers
  without being launchd-born is a stray (attributed to sshd, no keychain). The core is upstream's `Herdr Core.app`
  (`~/.local/share/herdr-core/active/`, official installer); on the mini `com.jkrumm.herdr-core` is only a one-shot
  starter, the MacBook's Herdr app starts its own. No wrapper at `~/.local/bin`, no Homebrew core: `docs/herdr-core.md`
  §How the core runs now.
- **`ssh iumac '<cmd>'` runs any command on the MacBook** and `ssh -t iumac` opens a shell (dispatcher `scripts/iumac-gate.sh`, verbs in `docs/remote-dev.md` §mini → iumac); it carries no SSH identity. A dotfiles pull and its link targets: `ssh iumac dotfiles-sync` (ff-only, `config/macbook-sync.tsv`). Another checkout: `ssh iumac repo-pull <name>`. A file in a folder macOS protects: `macbook-file ls|get|put` (§Files). Work that needs the human: `ask-human.sh ask … --cmd`.
- **Never `ssh mini 'claude …'`**, and never start a core from ssh. The Max credential lives in the login
  keychain, unreachable from an ssh session: the daemon comes up `Not logged in`, silently falls back to API
  billing, and still looks healthy in `claude agents`. `rd work` spawns *through* the launchd core (a GUI-session
  child) precisely to avoid this.
- **A core's env is every terminal's env**, and `hc run` forwards nothing: choose the Claude account on the
  command (`CLAUDE_CONFIG_DIR`, unset = `iu`), never by inheritance.
- **Full Disk Access sits on `Herdr Core.app`** (one human grant per machine, survives updates; terminal programs take
  their holder's identity). A terminal whose holder predates the bundle keeps the old identity until it ends. A frozen
  agent at 0 % CPU = a missing grant or an AppData dialog (`docs/tcc.md`, `make tcc-probe`/`tcc-check`). The launcher

  `~/.local/libexec/herdr-core-launcher` is now only the umbrella for `op` in the opbackup LaunchAgent.

### human-queue

**human-queue** — ssh gives the mini reach, not a fingerprint. Work needing a *present human* (biometric `op`, the ACL
push, a person-only call) is enqueued on the mini with `ask-human ask "…" [--cmd … | --need secret|hands|place]` (pushes to the MacBook by default;
`--no-push` / `HUMAN_QUEUE_PUSH=0` enqueues only); `make human-queue` **walks** each one on the MacBook
(r/already-done/deny/skip; `-run`, `-resolve`, `-deny ID=` one-shot; no TTY → a list). Through the queue the mini only *proposes* a string;
`run` needs a typed `yes` on a real TTY, and a push shows the exact string in a native dialog that executes only on a click.
No poller; no queued request runs without a present human. A command that needs no human is `ssh iumac '<cmd>'`, not a request. `ask` posts each request to the factory as an Errand (`--check <sh>` = exits 0 while
it is still needed; the factory runs it hourly) and prints its `errand_…` id; the queue file is only the offline fallback, posted
once the factory answers (`docs/remote-dev.md`). An unreachable MacBook or unanswered dialog leaves it open (and fires the
ntfy notify). `--key K` replaces older pending requests with that key, a producer's success path calls
`ask-human clear K`, and items expire (default 3d, `--expires`; `reap`); a lead that enqueued (`FACTORY_SESSION`) is told

the result via `factory session note`, and the Herdr sidebar's ✓/× resolve a row. Detail: `docs/remote-dev.md`.

### File shuttle

**File shuttle** — `smb://mini/jkrumm` on the MacBook, `~/Shuttle` the drop
folder, for ad-hoc **human** file movement only (code → `rd`/git; vault pages →
brain-sync; anything an agent reads must live on the mini). **A running `smbd` is not a working SMB server** (no NTLM hash, GUI-only fix). `docs/remote-dev.md`.
