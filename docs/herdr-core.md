# herdr-core + Herdr app — the design we run

herdr-core (`hc`) is a headless core that owns the PTYs; the Herdr desktop app is a native window on top of it.
Both machines run a launchd-born core (§How the core runs now); the MacBook runs the app and links the mini's core as machine `mini`.
This page is the design rules (§Port design), the facts they rest on (§Verified facts) and how the core runs and
resumes. Operational how-to: the `herdr` skill. Classic herdr's files are archived in
`~/.local/share/herdr-classic-archive/`.

## What the split buys

| Gain | Over herdr 0.9 |
|-|-|
| Core outlives every viewer; a core restart keeps the programs running (holders) | A herdr restart or upgrade kills every pane process |
| Agents run agents: `hc run` makes a child, `hc wait --children`, the parent gets notes, children end with the parent unless `--outlive-parent` | No parent/child model |
| One window over several machines (`hc machine add`) | `herdr --remote` attaches one client to one server |
| OpenRPC API (`hc schema`), `hc connect` over stdio/SSH, sequenced events with gap recovery | TUI JSON socket |
| UI as files: JSON layouts, JavaScript mods that hot-reload | Plugins only |
| Native window on libghostty's VT engine | TUI inside Ghostty |

## What it costs

- **No Claude conversation resume in core.** OSC 7501 carries no session reference, and Claude's record has none
  (fact 7). herdr-core #13 is closed as not planned until the protocol grows one; #15 proposes a `resume` key and
  has no maintainer answer. We record the session ourselves (§Verified facts, item 10).
- **App auto-update has no off switch** (herdr-app #207, open). The updater checks hourly. It never offers a managed core an update
  (fact 4); it does update linked cores (§How the core runs now).
- **TCC is keyed on the responsible process.** Since 0.1.17 that is the holder or core itself, and since 0.1.18 the
  signed `Herdr Core.app`, which holds the Full Disk Access grant once (§How the core runs now, `docs/tcc.md`).
- **Beta cadence, checksum-only manifests.** Six core and seven app releases between 2026-10-23 and 2026-10-30.
  `releases.herdr.dev` serves `core|app/latest.json` and `<kind>/<version>/manifest.json`. The SHA-256 comes from
  the same service, there is no index page, and the manifests carry no date. Dates come from the HTTP
  `Last-Modified` of a manifest (core 0.1.15: `Fri, 30 Oct 2026 18:48:59 GMT`) or the GitHub tags.

## Port design

Classic herdr is gone; these are the rules that came out of replacing it.

| Consumer | Rule |
|-|-|
| software-factory `HcRunner` + witness | Spawns over `hc connect` (contract below). The witness uses `events.subscribe`: `status`, `turn`, `lost`, `restarted`, `finished`, `removed`, `labels`; `missed` = replace state from the snapshot. A **core** restart is the stream ending (EOF), then reconnect and compare `server.status` `pid`. `restarted` is per terminal: a kept program was lost and replaced by a shell |
| `rd work\|read\|say\|agents` | hc direct (`say`: factory first). Space = the `herdr-app` doc entry whose `folder` is the repo root, else a new `sp-<repo>-<hash>` id (hash of the full root, so `~/SourceRoot/x` and `~/IuRoot/x` never share one); tab = a chosen `herdr.tab` id. `read` → `hc read`, `say` → `hc send` (refuses on `blocked`) |
| Factory spawns and hc-direct helper children | A factory spawn is a labelled tab; a helper child is an unlabelled child (`parent` = the spawning terminal): no pane, listed as the parent's `sub_agents`. Follow factory spawns with `factory follow --issue <id>`: a held (`queued:`) spawn has no hc terminal yet, so `hc wait --children` would return before it starts. On the hc-direct path use `hc wait --children all\|any` and the notes hc types into the parent |
| Appearance push (`claude-appearance.sh` / `appearance-sync.sh`, `scripts/hc-raw-input.ts`) | Needed because an unattached terminal gets fixed dark answers and a running program gets no push on a switch (fact 6). It is raw input over `terminal.attach` (`hc send` always adds Enter). Drop it only when a core release does both: unattached terminals answer from the Mac's appearance, and running programs get `?997` on a switch |
| Agent state (`agw agents`, argo `herdrStatus`, the sidebar) | The factory's session view (`factory read sessions`) is the one producer; `agw agents` reads `factory read sessions --live` and adds only recommendations and the Max quota. In the app: the sidebar status dots and agents list |
| `claude-relogin.sh --machine mini` | `hc run --on mini` into a labelled `relogin` tab (the mini core is a launchd GUI-session child with the keychain) |
| iris herdr destination | `terminal.list` (labels) + `terminal.send` over `hc connect`; the destination value stays `"herdr"` |
| Claude sessions after a reboot (`resume_agents_on_restore`) | Claude's SessionStart hook sets `jk.claude.session=<id>` and `jk.claude.config=<CLAUDE_CONFIG_DIR>` on its own terminal (`jk.claude.config=` for `iu`; `key=` removes a label, so a reused terminal never keeps the previous account). `hc-resume` (on a `restarted` event, on its own start, after every reconnect and on a `missed` snapshot, since a `restarted` event can fall into a gap) types `CLAUDE_CONFIG_DIR=… CLAUDE_ACCOUNT_PICKED=<id> claude --resume <id>` (`unset CLAUDE_CONFIG_DIR; CLAUDE_ACCOUNT_PICKED=iu claude …` when the label is absent) into each kept shell that carries the labels: one attempt at a time per terminal, and only while its foreground is still a login shell. Labels survived a `kill -9` of a kept program and a core restart; they live and die with the terminal, so nothing needs pruning. See fact 10 |
| Without the Herdr app | `ssh -t mini hc` |

### Spawn contract (HcRunner, `rd`)

- **Always pass `cwd`.** Through the API the default is the core's cwd (`/`).
- **Prompt as argv:** `["claude", …flags, "<prompt>"]`. Claude takes the first prompt as an argument (fact 7).
  `first_message` reports only template runs.
- **Account in `env`:** `CLAUDE_CONFIG_DIR` set, or absent for `iu`. Never an empty string, never inherited.
- **Parent:** a hidden child passes `parent` = the spawner's terminal and no labels. A tab (`rd work`) passes
  `no_parent: true`. The CLI defaults `parent` to the calling terminal, and a child ends with its
  parent's program, so a tab spawned without it would die with the terminal that spawned it.
- **Placement without a window:** labels `herdr.space=<id>` + `herdr.tab=<chosen id>`, plus `keep: true`. The app
  adopts them the next time it sees the core (fact 1). The tab enters the `herdr-app` doc only then (the app also
  writes the terminal's `where` label), so name it after that: set its `name` with `doc.set` against the version
  just read, and retry on `conflict`. Whether the app adopts a tab entry written before adoption is not verified (fact 9). Touch only tabs and spaces we created.
  The app guide says to change structure with commands, so this write is the fragile part. Without it the tab is
  numbered.

## Verified facts (2026-10-31, core 0.1.15, app 0.1.10)

Proven in scratch cores (own `HC_SESSION`, scratch `XDG_*`) and a scratch Herdr.app.

**1. Placement by label.** Labels alone create spaces and tabs, and no window is needed: `herdr.space=<id>` with an
unknown id makes a space with that id, named after the folder; `herdr.tab=<id>` makes a tab with that id. Without a
`herdr.tab` the tab is numbered, not named after the terminal. A `doc.set` on `herdr-app` renames a tab live. The app
writes a `where` label (`proj / 3`) back, but no `herdr.tab`.

**2. env and hidden workers.** `env` on `terminal.run` reaches the program. `terminal.wait {children: all}` returns after
the child's exit with `reason: children` and its `exit_code`. An unlabelled child gets no pane in the app:
`herdr-app ls` shows it only under its parent's `sub_agents`.

**3. Quitting the app keeps a launchd core** (terminals stay `live`). herdr-app #219 is a core started by the app (no
LaunchAgent), which both machines avoid.

**4. Managed installs.** The core decides from its own path: `/Cellar/` → `homebrew`, `/mise/installs/` → `mise`,
`/nix/store/` → `nix`, an unwritable folder → `system package manager`, else `null`. `hc update` refuses a managed core,
and the app reads `managed` from `server.status` and never offers it an update.

**5. TCC freezes a launchd core's programs** without a file-access grant: `ls ~/Documents` (also Desktop, Downloads)
hangs on a dialog nobody sees on the headless screen. The grant: §How the core runs now.

**6. Display queries.** A probe answered OSC 10/11, DECRQM 2031 and DSR 996:

| Where | OSC 11 | DSR 996 |
|-|-|-|
| bare core, no viewer, attached or `--bg` | `rgb:2828/2c2c/3434` (fixed) | `?997;1n` (dark) |
| app window, dark theme | `rgb:1717/1919/1d1d` | `?997;1n` |
| same running program after the app switched to light | unchanged, no `?997` push within 25 s (with `?2031h` on) | unchanged |
| new terminal opened after the switch | `rgb:ffff/ffff/ffff` | `?997;2n` |

The viewer's colours reach the core at attach (`terminal.attach` `display`). The core answers queries itself, so
mode 2031 reads `2` (reset), and no change is pushed. The mini's agents mostly run unattached, so they always see
dark.

The push goes in as raw input: `scripts/hc-raw-input.ts` opens `hc connect`, sends `hello
{framed: true}`, attaches with the terminal's own size (no resize, no `display`) and writes the bytes as a type-0 frame
on the attach channel. Frames (read off `hc attach` through a socket proxy; the schema names them without a layout):
`u32le channel | u8 type | u32le length | payload`, channel 0 = JSON-RPC (type 0), types 0 data / 1 credit / 2 close.
No credit frame is needed for input to land. `claude-appearance.sh dark|light|session` uses it for terminals whose status
app or foreground program is claude/opencode.

**7. Events and status.** `hc events --json` lines are JSON-RPC notifications:
`{"method":"event","params":{"seq":N,"terminal":"t5","type":…,"data":…}}`, plus `{"method":"heartbeat","params":{"seq":N}}`
every 15 s. The first line is the snapshot `{"seq":5,"terminals":[…]}`. Shapes seen:

| type | data |
|-|-|
| `created`, `restarted` | the full terminal record |
| `status` | `{"records":{},"reported":true,"status":{"app":"claude-code","state":"working"}}` |
| `turn` | `{"state":"done","turn":1}` (a plain login shell has a `turn` too, and it rises as commands run; hc-reap's orphaned-shell rule reads it as the activity signal) |
| `title` | `{"title":"✳ Claude Code"}` |
| `foreground` | `{"argv":[…],"cwd":…,"name":"zsh","pid":12654}` |
| `labels` | `{"labels":{…}}` (the full set) |
| `lost` | `{"exit_code":null,"finished_ms":null,"reason":"signaled","signal":9}` |
| `doc` | `{"name":"resume","version":1}` (no terminal) |

`kill -9` on a kept Claude gave `lost` then `restarted` (argv `/bin/zsh -l`, same address). `hc server restart` of the
core ends the subscription stream and keeps every terminal live under the same holder. A subscriber that
stopped reading while ~5000 4 KB label writes went in got 18 events, then
`{"method":"missed","params":{"seq":15191,"terminals":[…]}}` and the stream resumed after that seq. The writers never
blocked, and `hc ls` answered in 0.0 s. One earlier run handed the reader a truncated JSON line before recovery.
Claude 2.1.316's record is `{"app":"claude-code","state":"done"}`, with no session id. `doc.set` is
compare-and-set: a stale version returns `conflict` ("is at version 1, not 0").

**Known gap: API-error turns (core 0.1.21, Claude Code 2.1.323, upstream herdr-core #267).** A turn that ends on `Please run /login · API Error: 403 … Cloudflare` is reported `blocked` (auth), and one that ends on `API Error: Server error mid-response` is reported `error`, both above an empty `❯` prompt with no dialog. `hc send`/`hc keys` refuse the `blocked` one (exit 9), and only `--force` types. The state is not classified in this repo (the core is upstream's binary), so there is no wrapper fix: `rd say` keeps refusing `blocked`, and a caller that resumes after a transient API error must read the screen and use `--force` only when the error line sits above an empty prompt (the factory does). Drop that workaround when #267 lands.

**8. Keys.** A `keys.json` action is a command (`name` or `name:value`, value = first argument), `send:<text>`,
`<mod>.<command>` (to that mod's `nextCommand()`), or `terminal`. There is no shell action, and one bad action stops
the whole file from loading. `terminal.open {argv, folder, place: tab|right|down, name}` and `terminal.peek {terminal}`
exist. There is no float command.

A `<mod>.<command>` reaches **shown** copies only, so `jk-keys` sits in `jk.json` as a zero-width block. A
`terminal.peek` right after `hc run` fails with `no running terminal` (the window learns of a terminal through the core's
events), so the mod waits until `terminals()` lists the address first. With `--rm`, the terminal and the peek vanish when
the script exits.

**9. Spawn facts.** `outlive_parent: true` keeps a child running after its parent's program ends. `claude --resume <id>
"<prompt>"` is valid, but `--resume` takes an optional value, so an id must always be passed or the prompt is read as the
id. A `doc.set` of a `herdr-app` space+tab entry before any terminal exists is accepted (stale version → `conflict`);
whether the app adopts a pre-written tab entry is **not** verified. The doc's value is
`{spaces: [{id, name, folder, tabs: [{id, name, root}]}]}`; software-factory still reads it defensively and falls back to
a stable `sp-<dir>-<hash>` id. `hc connect` STARTS a core when none runs, so a subscriber must check that launchd's core
is running before it connects. hc refuses a terminal name that can read as an address (`t7`).

**10. Resume.** `hooks/hc-session-label.ts` labels its own terminal on SessionStart
(`jk.claude.session=<id>`, `jk.claude.config=<CLAUDE_CONFIG_DIR>`, empty for `iu`, `jk.claude.mcp=<names>`) and clears the session label on
SessionEnd; it only runs `hc` when `HC_TERMINAL_ID` is set. `scripts/hc-resume.ts` (LaunchAgent `com.jkrumm.hc-resume`,
`make hc-resume-setup`) subscribes over `hc connect` and types `CLAUDE_CONFIG_DIR='<dir>'
CLAUDE_ACCOUNT_PICKED=<account> claude --dangerously-skip-permissions --strict-mcp-config --resume <id>` (plus one `--mcp-config` per admitted name, and `--model`/`--effort`; `unset CLAUDE_CONFIG_DIR; CLAUDE_ACCOUNT_PICKED=iu claude …`
without the label; `env CLAUDE_CONFIG_DIR=…` for a dir no account names) into a terminal whose
foreground is positively a login shell (a `restarted` event, whose record has no foreground fact yet, may use the terminal's own program instead). A subscribed `hc connect` connection answers no requests, so each send is
a `terminal.send` on its own short-lived `hc connect`. Scratch-core proof recipe: `docs/recovery-drill.md`.

SessionEnd clears the label only for `reason` `prompt_input_exit` or `logout` (SIGTERM fires `other`, which must stay
resumable). A `restarted` event resets the per-terminal attempt (a new loss resumes again); snapshots need the foreground
fact; each send re-reads the terminal (`terminal.get`) and skips unless its foreground is still a login shell with the same
session label (an unknown foreground, `null` or absent, is retried by the next snapshot and never typed into; only a
`restarted`-triggered send lets the terminal's own program stand in for an absent key), under a 15 s deadline. `hc connect` would start a core, so hc-resume runs `scripts/lib/core-up.sh` (the socket answers AND a launchd-born core exists) before every connect (skipped when `HC_SESSION` is set): no such core means backoff retries, never an auto-start. Not mirrored on resume: the `c` launcher's env (`ENABLE_TOOL_SEARCH`, lane vars); `--model` and `--effort` come from the terminal's argv. A terminal sitting at a shell prompt
that carries a session label (the claude exited without SessionEnd, e.g. the shell was reused) is resumed too, once.
Labels live and die with the terminal, so nothing needs pruning.

**Rescan (issue 1367).** The subscribe snapshot is read once, seconds after the core starts, when most terminals'
foreground is not yet a login shell, and nothing produces a later one (sessions then sit at a shell until the job
restarts). Each connection (hc-resume's own start and every
reconnect) now also re-reads the roster with `terminal.list` on a short-lived connection, every 15 s for the first 10
minutes, then every 60 s for as long as a labelled terminal's foreground is still unknown, and runs it through the snapshot
rules above (positively a login shell, no live agent, one attempt per terminal and session, the pacing below). The reads
end when 10 minutes are over and every resumable terminal is running or skipped on purpose. Only live, kept terminals are
read. Every skip is logged once per terminal and reason as `skip <addr>: <reason>`: `foreground unknown`, `foreground is
<program>` (also `, not a login shell`), `live <app> session (agent status)`, `unusable session label`; a terminal already
running `claude` is not a skip. `rescan failed: …` logs the first failed read of a streak. No knob: the intervals are
`DEFAULT_RESCAN` in `scripts/hc-resume.ts`.

**Non-Claude programs in named tabs (issue 3160).** A reboot loses any non-Claude program in a named tab (hc-resume restores only what a label describes). Two rules, and nothing is ever typed without the opt-in:

- **Opt-in rerun.** A terminal labelled `jk.resume.cmd=<command>` (set by whatever starts it, e.g. `hc run --label jk.resume.cmd='bun run preview'`) that sits at a login shell gets that one-line command typed once, through the same guards (positively a login shell, no live agent, `terminal.get` re-check, one attempt per terminal and command) and the same pacing as a Claude resume. A running program is never touched; an empty command or one with a control character (a second command) is skipped as `unusable jk.resume.cmd label`. The log line is `resume <addr> jk.resume.cmd (rerun)` (the command text is never logged). A `jk.claude.session` label wins over it. A command that this process saw running is never retyped (only a `restarted` event for it is); but a fresh hc-resume process that finds the tab at a shell types it, also when the program was ended by hand before a restart of the job, so a starter that wants "once per boot" should not label a program the owner stops on purpose.
- **Report what cannot come back.** In a terminal with the `where` label (a named space/tab) and neither label, hc-resume only observes: every rescan keeps the foreground program (name only, never its arguments) in `~/.local/state/hc-resume/programs.json` (`HC_RESUME_STATE`), read every 60 s after the 10-minute window for as long as it runs. When such a terminal is later found positively at a login shell and the program was seen before this boot (`sysctl kern.boottime`), or a `restarted` event arrives for it, it logs `not restorable: <addr> <space> / <tab> <program>` once and forgets it; a program that ended after the boot is the user's doing and stays silent. A program stopped by hand within one read (60 s) before a reboot, or before the first post-boot read, cannot be told apart from a lost one and is reported too. Unnamed helper terminals are not observed. `make recovery-check` prints each such tab still at a shell (§devhost-health Recovery after a boot). Rollback: revert the commit; the state file is inert.

**The core resumes first (OSC 7577).** When the holder dies or the Mac reboots, the core starts a program again if the
program told it how. A conversation does: `hooks/hc-session-label.ts` writes a signed report to Claude's terminal at
SessionStart, naming Claude's process and `scripts/hc-core-resume.sh`, and labels the terminal `jk.claude.resume=core`.
Factory terminals get none (`plan:` tabs do), nor does `claude -p`; a deliberate exit withdraws it. The script waits for
the tailnet and for one of three places 3 s apart (`~/.local/state/hc-resume/places/`, `places.log` has every start), runs
the line hc-resume would type, and leaves a login shell. A place is freed by the resumed session's SessionStart, by the
script's end or after 30 s. hc-resume leaves such a terminal alone for 60 s after its program ended, then types only into a
login shell with no live agent. A scratch core's terminals do not get the client's
environment: set it through the `shell` key of its `config.toml`.

**Resume pacing (issue 1033).** Unpaced, 25 `claude --resume` after a panic reboot started within 9 ms and the load
average reached 404: sshd and tailscale answered only after about 7.5 minutes (`docs/incident-2026-11-13-mini-panic.md`).
hc-resume now queues the terminals it would resume and starts them paced. Which terminals, the order and the account are
unchanged; only when each starts differs.

| Knob (env of `com.jkrumm.hc-resume`) | Default | Meaning |
|-|-|-|
| `HC_RESUME_MAX_INFLIGHT` | 3 | Sends in flight at once; the next starts when one settles |
| `HC_RESUME_STAGGER_MS` | 3000 | Minimum gap between two starts, also when a slot is free |
| `HC_RESUME_TAILNET_WAIT_MS` | 120000 | The first start waits up to this long for `tailscale status` to say Running, asked of the daemon `scripts/lib/tailscale-cli.sh` selects (0 = off; no `tailscale` binary = no wait; on timeout it resumes anyway) |

A missing or invalid value falls back to the default. To change one, add it to `EnvironmentVariables` in
`scripts/com.jkrumm.hc-resume.plist.template` and run `make hc-resume-setup`. Expected curve for 25 sessions on defaults
(design estimate from the cap, not yet measured on a reboot): sshd and tailscale are reachable as soon as the machine's own
boot allows, because hc-resume adds at most 3 starting Claudes at any moment; the last send is typed about 25 × 3 s ≈ 75 s
after the tailnet is up (a start is the typing of the line, Claude itself then takes its own time to load), so all agents are
back about 2 to 3 minutes after tailnet-up. The startup line `pacing: …` in `~/Library/Logs/hc-resume.log` shows the values
in force; each `resume <addr>` line is stamped, so the real curve reads straight from the log after the next reboot. How to
read it, and the owner's drill that measures it without a reboot: `docs/recovery-drill.md`.

## How the core runs now

Core 0.1.18 and later is upstream's own app. Everything below follows from that one fact; there is no wrapper, launcher,
pin or nightly updater of ours around it.

**Install.** The official installer (`curl -fsSL https://releases.herdr.dev/core/install.sh | sh`, `HC_INSTALL_DIR` unset)
puts `Herdr Core.app` (Developer ID team `2W9652Q7QR`, identifier `dev.herdr.core`, notarized and stapled) at the fixed
path `~/.local/share/herdr-core/active/Herdr Core.app` (`~/.local/share/herdr-core/current` is a link to it) and the entry
points `~/.local/bin/herdr-core` and `~/.local/bin/hc` (a link to `herdr-core`) pointing into the bundle. A fresh install
starts no core. `make herdr-core-setup` (both machines, idempotent, safe with agents live) runs the installer only when the
bundle is missing, after removing an entry link that points into this repo or into Homebrew so the installer cannot write
through it. A Homebrew-installed core is "package-managed": `hc update` refuses it and it has no bundle identity. Upstream
has no formula (herdr-core #109).

**Identity.** The core, each holder (`herdr-core hold`) and the programs in terminals are attributed to the holder or the
core itself (every holder re-execs with a responsibility disclaimer since 0.1.17), so macOS judges file access on the
`Herdr Core.app` bundle. The owner grants Full Disk Access once per machine to that path (System Settings, a human step,
`docs/tcc.md` §One-time grants); the grant is keyed on the signing identity and survives updates. Local Network and
microphone prompts appear once on the machine's screen. Upstream still says session-scoped AppData consent on macOS 26 may
prompt anyway, so nothing here promises "never again".

**Starter (mini only).** `com.jkrumm.herdr-core` (`scripts/com.jkrumm.herdr-core.plist.template`) is a starter, not the
core: `RunAtLoad`, never `KeepAlive`, program `Herdr Core.app/Contents/MacOS/herdr-core serve`, `ProcessType Interactive`,
log `~/Library/Logs/herdr-core.log`. `serve` outside ssh detaches into upstream's own one-shot launchd job (the process
shows as `herdr-core --hc-launchd /tmp/hc-launchd-…`, parent pid 1, in the GUI session, so the Claude Max keychain
login is reachable) and the starter exits 0; the detached process is the core. Re-running the starter while a core runs is
harmless (`serve` finds the lock and exits), booting it out does not stop the core, and `make herdr-core-setup`
bootstraps it only when it is not loaded. The environment of the core is the environment of every terminal (`hc run`
forwards nothing): a clean launchd env is why no Claude runs as a non-persisting child session; choose the Claude account
on the command line, never by inheritance. A changed starter applies at the next login.

**MacBook.** No job of ours. The Herdr app starts the core through the same launchd path and links the mini with
`hc machine add mini --name mini` (once; ssh config host `mini`). `herdr-core-setup` there only ensures the bundle and
removes a stale `com.jkrumm.herdr-core` / `-update` LaunchAgent.

**Core up** is defined once, in `scripts/lib/core-up.sh`: the default socket answers (bare `nc -U`, never an `hc` call)
**and** a launchd-born core exists (`ps`: `herdr-core --hc-launchd`, parent pid 1). Used by `lib/core-health.sh`
(heartbeat component `core`, `doctor.sh`), `rd`'s `require_core`, `claude-relogin`, `hc-events`, `hc-resume`, `hc-reap`
and `recovery-check`. Any `hc` call auto-starts a core when none answers, which is why every consumer asks `core_up` first.

**Strays.** A core started by a client (`herdr-core connect` over ssh, upstream herdr-core #12; a `hc` call while no core
runs) answers on the same socket but is attributed to sshd and has no keychain: Claude silently falls back to API
billing. It fails `core_up`'s second clause, so heartbeat and doctor FAIL with the fix (stop it, `hc server stop` keeps
the terminals as shells but ends their programs and hc-resume resumes the Claude sessions, then `launchctl kickstart gui/<uid>/com.jkrumm.herdr-core`). Protection is structural: the mini's core is
always started by launchd, the MacBook never starts it, and nothing wraps `~/.local/bin/hc` (the installer and `hc update`
rewrite those links).

**Probes.**
- `make tcc-probe`: a fresh `hc run` terminal lists `~/Documents ~/Desktop ~/Downloads` (MacBook: also the 1Password group
  container), then `scripts/hc-responsible.py` asks `responsibility_get_pid_responsible_for_pid` for the core and every
  holder and exits 1 listing any whose responsible process is not inside `Herdr Core.app` (a Homebrew Cellar herdr-core,
  sshd, a launcher). Terminals born before the cutover keep their old holder until they end, so offenders shrink over time;
  the heartbeat shows them as a WARN.
- `make herdr-core-status`: version, `core_up`, responsibility.
- `make op-tcc-probe` (MacBook): `op` in a Herdr terminal raises no AppData dialog; re-run after every core update.

**Updates.** `make herdr-core-update`, on each machine, runs `scripts/herdr-core-preflight.sh` first and then the official
`hc update` (run again when hc asks). Preflight, read-only: latest vs installed (equal = exit 0, nothing to do); the
changelog headlines between the two (`scripts/herdr-changelog.sh` prints them in full, core and app); the tarball's SHA-256
and its `Herdr Core.app` designated requirement against the installed bundle's; the live agents. Afterwards it checks
`hc --version`, `core_up`, the terminal count, responsibility, that the requirement did not change, and runs `make tcc-probe`. The daily drift check names a behind core (`check_herdr` in `scripts/drift-check.sh`); applying it is `make herdr-core-update` in a quiet window: an agent runs the mini's, never with `FORCE=1` and never on the core its own session runs in; the MacBook's core stays the owner's.

**Measured on 0.1.18 to 0.1.21 (2026-11-13, mini, 39 terminals, 18 Claude sessions idle):**
- The update itself kept every program (its own `make` kept running under the old holder). Upstream: "Updates restart the
  core while holders keep the terminals running"; `hc server restart` "programs keep running".
- The restarted core came up as a **stray** (`herdr-core serve` under `herdr-core connect` under sshd): the MacBook core's
  machine link reconnects at once over a persistent ssh master and wins against launchd (herdr-core #12). `core_up` FAILs.
- **`hc server stop` is not a repair: it replaces the holder, every terminal comes back as a shell and every program ends**
  (18 sessions; `hc-resume` resumed all 18 within seconds, a 295-turn session drew its screen after about three minutes).
- **`hc server restart` is:** all 18 programs kept, holder unchanged, the new core came up launchd-born. It runs as
  `hc --hc-launchd` (not `herdr-core --hc-launchd`), which `core_up` and `hc-responsible.py` now accept (they matched the <!-- cli-refs: ignore -->
  binary name and called a healthy core a stray). The target therefore repairs a stray with `hc server restart`. Untested:
  whether that also cures a core that was born as a stray (the test ran from a launchd-born core).
- Resumed sessions come back idle at their prompt, they do not carry on the turn.
- An agent may run `make herdr-core-update` in a quiet window, never with `FORCE=1`; `hooks/herdr-core-guard.ts` denies the other core verbs to every Claude session. The mini's update runs from the MacBook session (`hc run --on mini --no-parent --bg --name core-update --cwd <mini checkout, absolute>
  "make herdr-core-update"`, then `hc read`), never over ssh. The MacBook's own core is the owner's, from a plain terminal outside Herdr and Claude. The update's own terminal outlives the restart.

**Can a running core be updated with agents live?** Yes. Terminals and programs survive (above); the open risk is upstream
#133 (a reporter lost 15 sessions on a remote machine; upstream could not reproduce). The preflight refuses while any
terminal is `working` (`FORCE=1` is the owner's call), and counts the invoking session. 0.1.19 and later keep the core's
own environment across updates and restarts, **except the update to 0.1.19 or later itself, which takes the updater's
environment once**: run that one from a plain terminal outside Herdr and Claude, then `hc server restart --fresh` (0.1.20,
run outside Herdr) cures an inherited environment without ending programs, where `make herdr-core-clean-restart` ends them.

**Full Disk Access.** The grant is keyed on the bundle path plus the designated requirement (`identifier "dev.herdr.core"`,
team `2W9652Q7QR`, Developer ID). The path is fixed and the swap in place, so while the requirement is unchanged the grant
stays and nothing is asked again: verified identical for 0.1.18, 0.1.19 and 0.1.21 before updating (the preflight compares
it every time and exits 4 when it differs), and `make tcc-probe` passed on the mini after 0.1.21. Local Network and
microphone prompts appear once per core app; AppData prompts stay session-scoped on macOS 26 and may still appear: answer Local
Network/microphone, never "Allow" on AppData as a fix. There is no unattended update job: the Herdr app also updates cores,
and a second updater would race it.

**The app.** It checks hourly and has no off switch (herdr-app #207). Upstream says its first start after an app update also
updates linked cores; not observed here (the MacBook app went 0.1.13 to 0.1.15 and neither core moved). A staged update sits
in `~/Applications/Herdr.app.new.noindex` and applies on the next app start; the app quits once for it.

**Reading the changelogs** (`scripts/herdr-changelog.sh`; upstream `herdrdev/herdr-core` and `herdrdev/herdr-app`,
`CHANGELOG.md` on `master`). Triage every release between installed and latest into three piles:
1. **Needs an action from us.** Examples found 2026-11-13: app 0.1.15 / core 0.1.20, "terminals opened before core 0.1.20 can
   still end when Herdr quits": after the MacBook core is at 0.1.20 or newer, close and reopen the old terminals once or
   restart the Mac; core 0.1.18 Local Network and microphone prompts at the screen; app 0.1.13 Find needs
   `terminal:cmd-f terminal.search` in keys.json (`scripts/herdr-app-keys.sh` binds it); app 0.1.14 mod API (top of a mod's
   file runs once and is shared by all copies: per-copy state belongs in the class; our `config/herdr-app/mods/jk-*`).
2. **Fixes something we hit.** 0.1.20: the core starts apart from the app also after login or reboot (the MacBook's
   force-quit-ends-terminals path), a command during a core restart no longer fails with "core did not start"; 0.1.19: a slow
   core gets 15 s to start; 0.1.21: a failing ssh login backs off (2, 5, then every 10 minutes) instead of hammering the
   mini, `hc machine login` reconnects at once; app 0.1.14: mods no longer all break after a while ("This view could not be
   re-rendered"), `herdr-app check` no longer adds a second Dock icon whose quit ends every terminal.
3. **Worth adopting.** Config, not code: core `config.toml` `restore_screen = true` (adopted 2026-11-13 in `config/herdr-core/config.toml`; 0.1.21: a kept terminal shows its last
   screen after a reboot, which helps reading a session `hc-resume` is about to resume; off by default),
   `draft_wait` (0.1.20: an agent message waits for an unfinished human draft, default at most a minute, left at the default; `rd say` and
   `hc send` into a terminal someone is typing in), `hc wait --children`, `hc wait` exit codes; app 0.1.15 drag a screenshot
   or file into a terminal (reaches Claude Code), a layout can name its toast mod, rows as tall as Ghostty; app 0.1.17
   `pane.resize` on ctrl-alt-arrows (adopted 2026-11-23, `scripts/herdr-app-keys.sh`).
Record the result in the update's commit message or a doc line; anything adopted is a tracked change, never a hand edit.

**What breaks it.**
- A wrapper at `~/.local/bin/{hc,herdr-core}` (the installer and `hc update` rewrite those links).
- A Homebrew core (no bundle identity, `hc update` refuses it).
- A core started over ssh or by the MacBook (stray, see above).
- Clicking "Allow" on an AppData dialog as the fix: that consent is session-scoped on macOS 26 and returns.
- A changed signing identifier or team on a future release: re-grant Full Disk Access then, and only then.

**Do not.** Start a core or open the Herdr app from an agent: a core's environment becomes every terminal's and `open` passes the caller's, so one `open -a Herdr` from Claude put `CLAUDE_CODE_CHILD_SESSION` in every terminal ("Transcript saving is off"; `hc-responsible.py` flags it, `make herdr-core-clean-restart` cures it). Put a wrapper script at `~/.local/bin`. Install the core through Homebrew. Start the mini's core over ssh
or from the MacBook (`hc` there when the core is down). Click Allow as a fix. Re-grant unless the signing identity
changes. Run `hc server restart|stop` or `hc update` outside `make herdr-core-update`'s conditions (quiet window,
verification).

State: `~/.local/state/herdr-core/`. Log: `~/Library/Logs/herdr-core.log`.

**Launcher (opbackup only).** `~/.local/libexec/herdr-core-launcher` (`scripts/herdr-core-launcher.c`, built by `make
herdr-core-launcher`, a prerequisite of `opbackup-setup` only) is the Full Disk Access umbrella for LaunchAgent programs
that call `op` (`docs/tcc.md` pattern "Launcher"). It was the core's program until 0.1.17 and still carries that name and
path because the grant is keyed on them; its source still has the old comments, because editing the file changes the hash
the build marker keys on and would trigger a rebuild that loses the grant.

## Core restarts, classified

- `stream ended (core restart?), reconnecting` in `~/Library/Logs/hc-resume.log` does not prove a core restart:
  hc-resume also prints it when it is itself stopped (a deploy restarts it on a changed script). A real core restart is
  followed by `no core:` or `resume` lines, never by a new `hc-resume started pid=…`; `hc-events.log` shows the same
  stream ending.
- A label survives its Claude exiting, so a count of labelled terminals is an upper bound on what needed resuming.
- launchd keeps no exit history, so a core crash respawn cannot be told from a kill.
- **Recovery after an app-triggered update is unproven** (never observed). The nearest measured case, an update that
  left the core a stray, needed a hand repair: hc-resume refuses to join a stray (§How the core runs now).

## Desktop layout (MacBook)

`make herdr-app-setup` converges the app onto `config/herdr-app/`. It's idempotent, and needs the window open to switch the layout and open spaces. It ends by switching layouts away and back, the only reload that picks up edits inside a symlinked mod folder.

| Piece | Source | Lands as |
|-|-|-|
| `jk` layout: the shipped `main` with `jk-spaces` instead of spaces + agents, `jk-tabs` as the tab bar, `jk-pane` as the pane header, `jk-status` as the bar beside `jk-glance`'s bar block (the `status` row of the work column: `glance-bar`, 735 px, props `{ "bar": true }`, then `status-bar`, `jk-status`; the sidebar has no glance block, so the spaces list has the room) (no right-hand columns, no `cmd-shift-b` / `cmd-alt-b` keys), theme `one-zinc-{light,dark}` following the system | `config/herdr-app/layouts/jk.json` | symlink |
| `jk-spaces`: Herdr's `spaces` mod (Apache-2.0) plus folders. Folders come from **`config/herdr-app/groups.json`**. A space joins the group naming its repo (worktrees follow their repo), the rest go to the fallback (`OTHER`). Folders fold (state in the app), a folded folder shows ● when a space in it needs you. A row is a status dot plus the name: filled while an agent works, is blocked or just finished, a dim ring while its agents are all idle; hovering the dot names the state. Mini spaces take their status from the mini core's terminals, most urgent wins: no letter avatar, no folder colors, no git tail, dense rows (19 px, 17 px under a worktree, a 6 px indent, 18 px folder headers) so every space shows without scrolling, this computer labelled `MacBook` | `config/herdr-app/mods/jk-spaces/` | symlink |
| `jk-status`: one compact chip per machine (icon, CPU %, RAM %; whole numbers in fixed 28 px cells, red from 85 %; CPU and RAM read every 5 s via `exec … { on }`, memory used = active + wired + compressed); the name, GiB and the mini's load are the tooltip and the click popup (history, top processes). The mini's chip adds a third figure, its load as a percent of the factory's admission ceiling, read from `shared("jk.factory.glance")` (`items[key=load]`, dropped when the factory has no answer or it is stale; amber from 75 %, red at the ceiling or when the factory's tone is bad). Claude usage per account (`5h/7d`, or the weekly figure alone for an account with no five-hour window, uncolored by quota, then `∑<pool>`: the statusline's plan-weighted 7-day use across accounts, also in the usage popup's header; dim when stale (over 30 min) or without a sample, with the sample age beside an aging or stale account; freshness is required from claude-account usage --json (no fallback), `login` when auth failed), every 60 s from `claude-account usage --json`, which reads its local quota cache only (the MacBook's includes the mini's samples). Bottom right: Uptime Kuma `▲up ▼down` over every active monitor (down count red, the down names on hover), every 60 s from Argo's `/uptime-kuma/monitors` (read on the mini with `secrets-run`, groups and paused monitors excluded). It shares its row with the glance bar, so it measures its own width (`on_size_change`) and drops what does not fit in this order: the palette hint, the other machines, the `⚠` login chip, Kuma, the quota; the "needs you" chip is the glance bar's | `config/herdr-app/mods/jk-status/` | symlink |
| `jk-glance`: the factory's items in the status bar (`Needs you`, `Working`, `Waiting`, `Queued`, `Shipped`, `Prod`, host CPU/RAM/Load, `Health`), each opening a popover on a click; the contract is software-factory `integrations/herdr/README.md`. One poll every 15 s: a single call on the mini reads `factory read needs`, `factory read overview`, `factory read issues --state all --limit 40` and `factory read sessions --live` (token through `secrets-run`, never argv) and the Console base URL from `FACTORY_CONSOLE_URL` in the mini's `~/.config/factory/env`. Each part keeps its last good answer; 2 min without one dims the block. Popover rows open the Console with `open` on this computer; with the URL unset the rows are inert and the tooltip says so. The Issues and sessions reads feed `shared("jk.factory.terminals")` (the header feed `jk-pane` shows): published only when both came from the same good poll and the map changed. The mod and its test live in the software-factory repo (`integrations/herdr/`, README there is the contract); `herdr-app-setup.sh` links it from `$FACTORY_DIR` (default `~/SourceRoot/software-factory`); with no checkout (the MacBook) `scripts/herdr-glance-sync.sh` pulls the live release's copy through the core (`hc exec --on mini tar`, no `ssh mini`, no 1Password) into `~/.local/share/herdr-app/jk-glance`: it compares `main.js` + `mod.json`, runs `herdr-app check` on a copy, swaps only if that passes (a failure leaves the running copy and exits 1 with the reason) and reloads the layout (`layout.switch main` then `jk`) when the app answers. It runs on every `make herdr-app-setup` and after every factory deploy: the factory's `deploy.sh` starts the mini's `~/.config/factory/post-deploy` (a link to `scripts/factory-post-deploy.sh`, installed by `make setup` on the mini), which calls `ssh iumac herdr-glance-sync` and always exits 0 (an unreachable MacBook converges on the next deploy or `make herdr-app-setup`). Rollback: remove `~/.config/factory/post-deploy` | software-factory `integrations/herdr/jk-glance/` | symlink |
| `jk-details`: the popup behind a click (it opens with its bottom edge 10 px above the clicked field, centered on it; the card measures itself, remembers its height per kind and re-places itself once when the guess was off, so a growing or shrinking content always sits right) on a machine (15-min CPU and memory history plus the top 10 processes on that machine, live) or on the usage (each account's plan as Anthropic now names it: Max 5x = Max, Max 20x = Ultra; 5-hour and 7-day % with reset countdown and clock time; a note with the age when the data is aging (over 10 min) or stale (over 30 min), or the login expired). The process table has a fixed height, so the popup doesn't jump when it loads | `config/herdr-app/mods/jk-details/` | symlink |
| Claude problems: `jk-status` reads **`claude-account health --json`** every 5 min: login and quota health of both machines (the peer read through its core, ssh as fallback; an unreadable login is a warn), each problem with its fix command. It's the same source Tinycast reads; the app implements no quota or expiry logic of its own. Any row that isn't ok adds a `⚠ <id>·<machine>` chip (amber warn, red fail). The usage popup lists them under their account, with a **Re-login** button that runs the row's `fix` detached, only when it is exactly `claude-relogin <id> --machine macbook\|mini` (§Re-login in `docs/claude-accounts.md`) | `jk-status`, `jk-details` | — |
| `jk-tabs` + `jk-new`: clones of the shipped `tabs` and `new-menu` (0.1.11; `mod.clone`). The only change in `jk-tabs` is that + opens `jk-new`; `jk-new` lists only the four Claude launchers from `config/herdr-app/programs.json` (`c` Opus medium, `ch` Opus high, `cs` Sonnet medium, `cf` Fable medium), in that order. Each entry runs `zsh -ic <launcher>`, so the installed check also passes on the mini, where remote checks find executables only and not shell functions. `programs.json` can add entries but cannot hide the built-in agents (a `null` run is rejected, an empty one is ignored), hence the clone. Re-clone after an app release changes either shipped mod | `config/herdr-app/mods/jk-{tabs,new}/`, `config/herdr-app/programs.json` | symlink |
| `jk-pane`: a clone of the shipped `pane` header (0.1.13), set in `layouts/jk.json` (`pane.header.content.mod`). In a terminal with an entry under `shared("jk.factory.terminals")` (key `mini/<terminal id>`, what a mini terminal's `PaneInfo.terminal` reads at runtime) the header says what that agent is about: icon, `#<issue>` (a non-lead adds its role, a session without an Issue shows only the role), the Issue's title, its phase, its summary; program name and folder are hidden. The tooltip has title, summary, repo, role and folder. `jk-glance` publishes that feed; a terminal without an entry keeps the shipped header, one line at 30 px | `config/herdr-app/mods/jk-pane/` | symlink |
| `jk-keys`: headless key commands, no UI. `jk-keys.brain-note` (bound to `cmd-e`) runs `scripts/brain-note.sh` for the focused terminal's repo as a peek over the tab (`hc run --bg --rm`, then `terminal.peek`; a terminal on another machine starts it there). It sits in `jk.json` as a zero-width block because `<mod>.<command>` reaches shown copies only. `scripts/herdr-app-keys.sh` binds the key in `keys.json` (jq merge: only our binding, an owner's binding on the same key wins) | `config/herdr-app/mods/jk-keys/` | symlink |
| Themes `one-zinc-*`: the terminal palette (`docs/theme.md`) plus a `colors` map for the chrome taken from basalt-ui's semantic tokens (background, card, sidebar, border, accent: the oklch values converted to hex), so sidebar, bars and popups read as basalt-ui rather than derived darker. `basalt-ui-*` is the Blueprint palette, converted from `config/ghostty/themes/` | `config/herdr-app/themes/` | symlink, pickable in Settings |
| Spaces shutterflow, ShutterflowOps, tinycast-extensions, finances, dotfiles | `SPACES` in `scripts/herdr-app-setup.sh` | `herdr-app do space.new`, skipped when one already works in that folder |
| Mini spaces: one per repo the mini core's terminals sit in, plus one per `groups.json` member that exists on the mini except `noMiniSpace` (label resolved to `~/SourceRoot/<name>` or `~/IuRoot/<name>`; the member `IuRoot` is the work root), filed into the same folders | the mini core's terminal cwds, `groups.json` | `space.new --machine mini`, skipped when already open. Spaces only, no agents |

A new repo gets its folder through one line in `groups.json`. Revert to stock with `herdr-app do layout.switch --name main`. The theme picker in Settings overrides the layout's theme.

A visible agent is a tab. A hidden child shows nowhere in the app (the `jk` layout replaces the agents mod); see it through
`rd agents` / `hc ls --json` (`parent`, `hidden_finished`). App telemetry is on by default; `HERDR_TELEMETRY=0` or
`DO_NOT_TRACK=1` turns it off (`~/.config/herdr-app/AGENTS.md`).
