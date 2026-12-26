# herdr-core + Herdr app — the design we run

herdr-core (`hc`) is a headless core that owns the PTYs; the Herdr desktop app is a native window on top of it.
Both machines run a launchd-born core (§How the core runs now); the MacBook runs the app and links the mini's core as machine `mini`.
Classic herdr 0.9 was removed in Wave 7 (2026-10-31); §Removal lists what it had and what replaced each part.
This page is the design (§Port design, written when the port was decided), the facts it rests on (§Verified facts)
and the upstream state. Operational how-to: the `herdr` skill.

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
  has no maintainer answer. We record the session ourselves (§Port design, resume).
- **App auto-update has no off switch** (herdr-app #207, open). The updater checks hourly. It never updates a
  managed core (fact 4), which is what pins the part that matters.
- **TCC is keyed on the responsible process.** Since 0.1.17 that is the holder or core itself, and since 0.1.18 the
  signed `Herdr Core.app`, which holds the Full Disk Access grant once (§How the core runs now, `docs/tcc.md`).
- **Beta cadence, checksum-only manifests.** Six core and seven app releases between 2026-10-23 and 2026-10-30.
  `releases.herdr.dev` serves `core|app/latest.json` and `<kind>/<version>/manifest.json`. The SHA-256 comes from
  the same service, there is no index page, and the manifests carry no date. Dates come from the HTTP
  `Last-Modified` of a manifest (core 0.1.15: `Fri, 30 Oct 2026 18:48:59 GMT`) or the GitHub tags.

## Port design

Decided 2026-10-31 (Wave 1); all of it is done and classic herdr is gone (§Removal). Every classic consumer had one fate.

| Classic consumer | Fate | hc-world replacement |
|-|-|-|
| software-factory `HerdrRunner` + witness | port | `HcRunner` over `hc connect` (spawn contract below). Witness on `events.subscribe`: `status`, `turn`, `lost`, `restarted`, `finished`, `removed`, `labels`; `missed` = replace state from the snapshot. A **core** restart is the stream ending (EOF), then reconnect and compare `server.status` `pid`. `restarted` is per terminal: a kept program was lost and replaced by a shell |
| `rd work\|read\|say\|agents` | port | hc direct (`say`: factory first). Space = the `herdr-app` doc entry whose `folder` is the repo root, else a new `sp-<repo>-<hash>` id (hash of the full root, so `~/SourceRoot/x` and `~/IuRoot/x` never share one); tab = a chosen `herdr.tab` id. `read` → `hc read`, `say` → `hc send` (refuses on `blocked`) |
| Factory spawns and hc-direct helper children | port | a factory spawn = labelled tab; a helper child = unlabelled child (`parent` = the spawning terminal): no pane, listed as the parent's `sub_agents`. Factory spawns are followed with `factory follow --issue <id>`: a held (`queued:`) spawn has no hc terminal yet, so `hc wait --children` would return before it starts. `hc wait --children all\|any` and the notes hc types into the parent replace `herdr agent wait` on the hc-direct path |
| `resume_agents_on_restore` | replace | Claude SessionStart hook sets labels on its own terminal: `jk.claude.session=<id>` and `jk.claude.config=<CLAUDE_CONFIG_DIR>`, or `jk.claude.config=` for `iu` (`key=` removes the label, so a reused terminal never keeps the previous account). `hc-resume` (on a `restarted` event, on its own start, after every reconnect and on a `missed` snapshot, since a `restarted` event can fall into a gap) types `CLAUDE_CONFIG_DIR=… CLAUDE_ACCOUNT_PICKED=<id> claude --resume <id>` (`unset CLAUDE_CONFIG_DIR; CLAUDE_ACCOUNT_PICKED=iu claude …` when the label is absent) into each kept shell that carries the labels: one attempt at a time per terminal, and only while its foreground is still a login shell. Labels survived a `kill -9` of a kept program and a core restart, and `terminal.list {labels}` filters on them. They live and die with the terminal, so nothing needs pruning (a core doc was the seeded design) |
| `herdr-reap.py` + `com.jkrumm.herdr-reap` | port | same rules over `terminal.list {all}` / `kill` / `rm` / `send` |
| `herdr-events.ts` + `com.jkrumm.herdr-events` | port | `events.subscribe` recorder, same JSONL dir; gap markers from `missed`, from stream EOF (core restart) and from an unparseable line |
| `herdr-groups.py`, `make herdr-groups*` | retire | `jk-spaces` folders; `groups.json` moved to `config/herdr-app/` (Wave 4) |
| `make agent-overview` pane + heartbeat `overview pane` component | **retire** | the app's sidebar status dots and agents list. Agent state comes from the factory's session view (software-factory, `factory read sessions`), the one producer; `agw agents` is its client (agent-workflows Wave 8) |
| `desk` (`herdr --remote mini`) | replace | the app (MacBook); terminal-only fallback `ssh -t mini hc` |
| `claude-relogin.sh --machine mini` | port | `hc run --on mini` labelled into a `relogin` tab. The mini core is a launchd GUI-session child with the keychain |
| `claude-appearance.sh` / `appearance-sync.sh` | **port** (Wave 4, `scripts/hc-raw-input.ts`) | still needed (fact 6): an unattached terminal gets fixed dark answers, and a running program gets no push on a switch. The push moves from `herdr pane send-text` to raw input over `terminal.attach` (`hc send` always adds Enter). Drop it only when a core release does both: unattached terminals answer from the Mac's appearance, and running programs get `?997` on a switch |
| `brain-note.sh` (prefix+e popup) | port (Wave 4, `jk-keys`, cmd-e) | a small mod: `keys.json` `"<key>": "jk-keys.brain-note"` reaches the mod's `nextCommand()`, which starts the script with `hc run --bg` and shows it with `terminal.peek` (fact 8) |
| `herdr-agent-state.sh` SessionStart hook | retire | Claude reports to the core natively over OSC 7501 (fact 7) |
| `herdr-server-start.py`, `_herdr-supervise`, `lib/herdr-ready.sh`, `herdr-upgrade.sh`, `herdr-wait-quiet.sh`, `herdr-skill-sync.sh`, `make herdr-{setup,upgrade,restart,status,launchd-status,server-start-test}` | retire | `com.jkrumm.herdr-core` + the Wave 8 upgrade target |
| heartbeat herdr component, `doctor.sh`, `brew-upgrade.sh`, `architecture-check` `herdr.*` regex, `mini-macos-update` pane snapshot | port | core up (`lib/core-up.sh`) + `hc server status` + responsibility + MacBook/mini version parity; the resume labels are the pre-reboot snapshot |
| `Brewfile` `herdr`, cask `penso/tap/herdr-gpui`, tinycast `so.pen.herdr-gpui` hotkey, `config/herdr/config.toml`, `config-gpui.local.toml` | retire | Herdr.app, bundle id `dev.herdr.app` (its `Info.plist`) |
| agent-workflows `agw agents` collectors (+ argo `herdrStatus`) | **retired** | the factory reads hc and is the one producer of agent state; `agw agents` reads `factory read sessions --live` and adds only recommendations and the Max quota (agent-workflows Wave 8). argo's `herdrStatus` carries hc's word through the factory |
| iris herdr destination (raw `herdr.sock`) | port | `terminal.list` (labels) + `terminal.send` over `hc connect`; the destination value stays `"herdr"` |
| hermes-agent `skills/herdr`, SOUL/AGENTS/config refs | port | hc-world skill text |
| shutterflow `scripts/fleet/*` + PROTOCOL | port | `hc run`/`send`/`ls`/`kill` |
| sy-serendipity AGENTS.md dev-server pane | port | `hc run --bg --name dev …` + `hc wait --output` |
| brain wiki (`wiki/engineering/herdr.md` and live how-to pages) | port | rewrite live pages; dated pages, log and podcasts stay history |
| IuRoot/prometheus-epx eval adapter `SubprocessHerdr` | port, owner pushes | `EP-XX` branch committed locally; the MR to colleagues is the owner's step |
| jkrumm.com published guide, weatherorb/basalt-ui/prometheus-stack plans, archives | history | untouched, listed in the final report |
| comments: ghostty, starship, ssh_config, usage-tracker, modelpick, homelab monitors, linewatch, image-gateway | port | one-line fixes when the file is touched anyway, listed otherwise |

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
  just read, and retry on `conflict`. Wave 2 verifies whether writing the tab entry before adoption also works. Touch only tabs and spaces we created.
  The app guide says to change structure with commands, so this write is the fragile part. Without it the tab is
  numbered.

## Verified facts (2026-10-31, core 0.1.15, app 0.1.10)

Run on the mini in scratch cores (own `HC_SESSION`, scratch `XDG_*`), one of them under a scratch LaunchAgent, plus
a scratch Herdr.app instance (`HERDR_APP_HOME`, `HERDR_CORE_DIRS` at a managed-path copy, `HERDR_RELEASES_URL`
pointed at a dead port). The MacBook was offline, so the app ran on the mini's screen. Everything was torn down.

**1. Placement by label.** `space.new` made `sp259f…`. Then:

```text
hc run --bg --name named-agent --label herdr.space=sp259f… sleep 900   → new tab "3" (number, not the terminal name)
hc run --bg --label herdr.space=sp259f… sleep 901                      → new tab "2"
hc run --bg --name ghost --label herdr.space=sp-doesnotexist …         → new space with id sp-doesnotexist, named after the folder
hc run --bg --name w3 --label herdr.space=sp259f… --label herdr.tab=tbwave3 …  → new tab with id tbwave3
doc.set herdr-app (tab tbwave3 name "wave 3")                           → the open window renames it live
```

The app writes a `where` label (`proj / 3`) back, but no `herdr.tab`. With the app quit, a `doc.set` that added
space `spdocmade` and two `hc run`s (into `spdocmade`/`tblead`, and into the unknown `sp-windowless`) showed up on
the next start as `docmade › 1` and `proj2 › 1`. Labels alone create spaces and tabs, and no window is needed.

**2. env and hidden workers.** `terminal.run {line: "echo CCD=$CLAUDE_CONFIG_DIR FS=$FACTORY_SESSION", parent: "t1",
env: {CLAUDE_CONFIG_DIR: …/.claude-me, FACTORY_SESSION: w1}}` printed `CCD=<home>/.claude-me FS=w1`.
`terminal.wait {children: all, terminal: t1}` returned after the child's exit with `reason: children` and the child's
`exit_code: 0`. In the app, an unlabelled child of `t5` got no pane: `herdr-app ls` shows it only as
`sub_agents: ['t6']` on `t5`.

**3. Quitting the app keeps a launchd core.** The scratch core ran under a LaunchAgent, with the app → `herdr-core
connect` attached. `herdr-app do app.quit` (what Cmd-Q runs): the core pid stayed `43314`, the holder stayed and all
6 terminals stayed `live`. #219 is a core started by the app (no LaunchAgent), which both machines avoid.

**4. Managed installs.** The core decides from its own path: `/Cellar/` → `homebrew`, `/mise/installs/` → `mise`,
`/nix/store/` → `nix`, an unwritable folder → `system package manager`, else `null` (`~/.local/bin` today). Copies at
fake paths answered `installed_by: homebrew|mise|nix|null`. Then `hc update --from ~/.local/bin/herdr-core --force`
gave:

```text
Cellar copy: {"error":{"hint":"brew upgrade herdr-core","kind":"refused","message":"…/Cellar/herdr-core/0.1.15/bin/hc belongs to homebrew"}}
plain copy:  {"now":"hc 0.1.15","restarted":true,"was":"hc 0.1.15"}
```

The app reads `managed` from `server.status`, never offers that core an update, and its `app.update_core` shells out
to `hc update`, which refuses. Its guide: "The first start after an app update also updates herdr-core" applies to
unmanaged cores only. Until Wave 8, the MacBook's `~/.local/bin` core can be bumped by the app behind the mini's back.

**5. TCC freezes a launchd core's programs.** A scratch core under a LaunchAgent ran `hc run --timeout 20 "ls
~/Documents"` (also Desktop, Downloads): each one hung (`still running`, exit 124). tccd logged
`AUTHREQ_PROMPTING service=kTCCServiceSystemPolicyDesktopFolder … responsible_path=…/herdr-core,
identifier=herdr_core-f387ea2416bec939`, so a dialog nobody sees on the headless screen. The responsible process is
the core binary, and its identifier is the ad-hoc one, so the grant is keyed to that build. Full Disk Access for
`~/.local/bin/herdr-core` is queued (`ask-human` `20261031T135442-12744`). Every core upgrade needs the grant again
(Wave 8 automates the ask).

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

Re-checked in Wave 4 on core 0.1.15 (scratch core): a probe in an unattached `hc run --bg` terminal read
`OSC11 rgb:2828/2c2c/3434`, `OSC10 rgb:ffff/ffff/ffff`, `DSR996 ?997;1n`, so the first half of the retirement test
still fails and the push stays. It now goes in as raw input: `scripts/hc-raw-input.ts` opens `hc connect`, sends `hello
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
| `turn` | `{"state":"done","turn":1}` (a plain login shell has a `turn` too, and it rises as commands run: on the live core on 2026-11-05 `hc ls` showed unnamed zsh terminals at turn 8 (hermes-agent), 14 (home) and 15 (an IuRoot shell) while fresh ones were at 0; hc-reap's orphaned-shell rule reads it as the activity signal) |
| `title` | `{"title":"✳ Claude Code"}` |
| `foreground` | `{"argv":[…],"cwd":…,"name":"zsh","pid":12654}` |
| `labels` | `{"labels":{…}}` (the full set) |
| `lost` | `{"exit_code":null,"finished_ms":null,"reason":"signaled","signal":9}` |
| `doc` | `{"name":"resume","version":1}` (no terminal) |

`kill -9` on a kept Claude gave `lost` then `restarted` (argv `/bin/zsh -l`, same address). `hc server restart` of the
scratch core ended the subscription stream and kept every terminal live under the same holder. A subscriber that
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

Wave 4 proved the mod route in a scratch app (0.1.10, scratch core, app home and `HERDR_APP_HOME`): `herdr-app do jk-keys.brain-note`
(what a `keys.json` `"<key>": "jk-keys.brain-note"` runs) reached the mod's `nextCommand()` as `brain-note`. A `<mod>.<command>`
reaches **shown** copies only, so `jk-keys` sits in `jk.json` as a zero-width block. The mod ran `hc run --bg --json --rm --cwd
<focused terminal cwd> -- bash -c 'exec bash "$HOME/…/brain-note.sh"'` and the peek showed the script. A `terminal.peek` issued
right after `hc run` failed with `no running terminal "t12"` (the window learns of a terminal through the core's events), so the
mod waits until `terminals()` lists the address first. With `--rm`, the terminal and the peek vanish when the script exits.

**9. Spawn facts (Wave 2, scratch cores).** `outlive_parent: true` keeps a child running after its parent's program ends
(the parent killed, the child with the flag stayed live, the one without was killed). `claude --resume <id> "<prompt>"` is
valid, but `--resume` takes an optional value, so an id must always be passed or the prompt is read as the id. A
`doc.set` of a `herdr-app` space+tab entry before any terminal exists is accepted (version 0 → 1, stale version →
`conflict`); whether the app adopts a pre-written tab entry is **not** verified (no app on the mini). The doc's shape is
verified against the live doc (2026-11-01, version 86, read with `doc.get {name: "herdr-app"}` over `hc connect`): the
value is `{spaces: [{id, name, folder, tabs: [{id, name, root}]}]}`. software-factory still reads it defensively and
falls back to a stable `sp-<dir>-<hash>` id. `hc connect` STARTS a core when none runs (a `hello` on a fresh `HC_SESSION` did), so a subscriber must check that launchd's `com.jkrumm.herdr-core` is running before it connects (corrected 2026-10-31; an earlier note said it exits 2). hc refuses
a terminal name that can read as an address (`t7`).

**10. Resume (Wave 3).** `hooks/hc-session-label.ts` labels its own terminal on SessionStart
(`jk.claude.session=<id>`, `jk.claude.config=<CLAUDE_CONFIG_DIR>`, empty for `iu`) and clears the session label on
SessionEnd; it only runs `hc` when `HC_TERMINAL_ID` is set. `scripts/hc-resume.ts` (LaunchAgent `com.jkrumm.hc-resume`,
`make hc-resume-setup`) subscribes over `hc connect` and types `CLAUDE_CONFIG_DIR='<dir>'
CLAUDE_ACCOUNT_PICKED=<account> claude --dangerously-skip-permissions --resume <id>` (`unset CLAUDE_CONFIG_DIR; CLAUDE_ACCOUNT_PICKED=iu claude …`
without the label; `env CLAUDE_CONFIG_DIR=…` for a dir no account names) into a terminal whose
foreground is positively a login shell (a `restarted` event, whose record has no foreground fact yet, may use the terminal's own program instead). A subscribed `hc connect` connection answers no requests, so each send is
a `terminal.send` on its own short-lived `hc connect`. Proof in a scratch core (own `HC_SESSION`, scratch `XDG_*`, torn down):

```text
hc run --bg --keep --name standin sh -c '<SessionStart JSON> | CLAUDE_CONFIG_DIR=/tmp/hcs/cfgdir bun hooks/hc-session-label.ts; exec sleep 600'
  → labels {jk.claude.config: /tmp/hcs/cfgdir, jk.claude.session: 0d6f3a52-…}
bun scripts/hc-resume.ts &            → started; snapshot: nothing sent (foreground is sleep)
kill -9 <sleep>                       → lost, restarted (argv /bin/zsh -l)
  hc-resume.log: resume t2 0d6f3a52-… (/tmp/hcs/cfgdir)
  hc read: ❯ env CLAUDE_CONFIG_DIR='/tmp/hcs/cfgdir' claude --dangerously-skip-permissions --resume 0d6f3a52-…
  hc get: foreground argv [claude, --dangerously-skip-permissions, --resume, 0d6f3a52-…]
kill -9 that claude                   → restarted again: a second send (a new loss)
hc server stop; hc server start       → "stream ended, reconnecting"; the parked second terminal (kept, labelled) had a
                                         shell again: resume t3 1e7a4b63-… typed on the reconnect snapshot
```

SessionEnd clears the label only for `reason` `prompt_input_exit` or `logout` (SIGTERM fires `other`, which must stay
resumable). A `restarted` event resets the per-terminal attempt (a new loss resumes again); snapshots need the foreground
fact; each send re-reads the terminal (`terminal.get`) and skips unless its foreground is still a login shell with the same
session label (an unknown foreground, `null` or absent, is retried by the next snapshot and never typed into; only a
`restarted`-triggered send lets the terminal's own program stand in for an absent key), under a 15 s deadline. `hc connect` would start a core, so hc-resume runs `scripts/lib/core-up.sh` (the socket answers AND a launchd-born core exists) before every connect (skipped when `HC_SESSION` is set): no such core means backoff retries, never an auto-start. Not mirrored on resume: the `c` launcher's env (`ENABLE_TOOL_SEARCH`, lane vars); `--model` and `--effort` come from the terminal's argv. A terminal sitting at a shell prompt
that carries a session label (the claude exited without SessionEnd, e.g. the shell was reused) is resumed too, once.

**Rescan (issue 1367).** The subscribe snapshot is read once, about 13 s after the core starts, when most terminals'
foreground is not yet a login shell, and nothing produces a later one. On 2026-11-15 five of 16 resumed and eleven sessions
sat at a shell for 7 h 13 min until a restart of the job re-read them. Each connection (hc-resume's own start and every
reconnect) now also re-reads the roster with `terminal.list` on a short-lived connection, every 15 s for the first 10
minutes, then every 60 s for as long as a labelled terminal's foreground is still unknown, and runs it through the snapshot
rules above (positively a login shell, no live agent, one attempt per terminal and session, the pacing below). The reads
end when 10 minutes are over and every resumable terminal is running or skipped on purpose. Only live, kept terminals are
read. Every skip is logged once per terminal and reason as `skip <addr>: <reason>`: `foreground unknown`, `foreground is
<program>` (also `, not a login shell`), `live <app> session (agent status)`, `unusable session label`; a terminal already
running `claude` is not a skip. `rescan failed: …` logs the first failed read of a streak. No knob: the intervals are
`DEFAULT_RESCAN` in `scripts/hc-resume.ts`.

**Non-Claude programs in named tabs (issue 3160).** The 2026-11-23 reboot brought back all 10 Claude terminals and lost a `bun` dev preview in a named tab without a trace: hc-resume only knew `jk.claude.session`. Two rules now, and nothing is ever typed without the opt-in:

- **Opt-in rerun.** A terminal labelled `jk.resume.cmd=<command>` (set by whatever starts it, e.g. `hc run --label jk.resume.cmd='bun run preview'`) that sits at a login shell gets that one-line command typed once, through the same guards (positively a login shell, no live agent, `terminal.get` re-check, one attempt per terminal and command) and the same pacing as a Claude resume. A running program is never touched; an empty command or one with a control character (a second command) is skipped as `unusable jk.resume.cmd label`. The log line is `resume <addr> jk.resume.cmd (rerun)` (the command text is never logged). A `jk.claude.session` label wins over it. A command that this process saw running is never retyped (only a `restarted` event for it is); but a fresh hc-resume process that finds the tab at a shell types it, also when the program was ended by hand before a restart of the job, so a starter that wants "once per boot" should not label a program the owner stops on purpose.
- **Report what cannot come back.** In a terminal with the `where` label (a named space/tab) and neither label, hc-resume only observes: every rescan keeps the foreground program (name only, never its arguments) in `~/.local/state/hc-resume/programs.json` (`HC_RESUME_STATE`), read every 60 s after the 10-minute window for as long as it runs. When such a terminal is later found positively at a login shell and the program was seen before this boot (`sysctl kern.boottime`), or a `restarted` event arrives for it, it logs `not restorable: <addr> <space> / <tab> <program>` once and forgets it; a program that ended after the boot is the user's doing and stays silent. A program stopped by hand within one read (60 s) before a reboot, or before the first post-boot read, cannot be told apart from a lost one and is reported too. Unnamed helper terminals are not observed. `make recovery-check` prints each such tab still at a shell (§devhost-health Recovery after a boot). Rollback: revert the commit; the state file is inert.

**The core resumes first (OSC 7577).** When the holder dies or the Mac reboots, the core starts a program again if the
program told it how. A conversation does: `hooks/hc-session-label.ts` writes a signed report to Claude's terminal at
SessionStart, naming Claude's process and `scripts/hc-core-resume.sh`, and labels the terminal `jk.claude.resume=core`.
Factory terminals get none (`plan:` tabs do), nor does `claude -p`; a deliberate exit withdraws it. The script waits for
the tailnet and for one of three places 3 s apart (`~/.local/state/hc-resume/places/`, `places.log` has every start), runs
the line hc-resume would type, and leaves a login shell. A place is freed by the resumed session's SessionStart, by the
script's end or after 30 s. hc-resume leaves such a terminal alone for 60 s after its program ended, then types only into a
login shell with no live agent. Measured on a scratch core on 2026-12-26: holder killed with five idle conversations, all
five back in 17 s, each once, each in its own conversation. A scratch core's terminals do not get the client's
environment: set it through the `shell` key of its `config.toml`.

**Resume pacing (issue 1033).** After the 2026-11-13 panic reboot, 25 `claude --resume` started within 9 ms and the load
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

## Removal

Classic herdr (the `herdr` 0.9 CLI/server, formula `herdr`, cask `penso/tap/herdr-gpui`) was removed in Wave 7 on
2026-10-31, on both machines. Classic Claude sessions were not carried over (no `--resume` into hc). What it had and
what replaced each part, from §Port design:

| Classic had | Replaced by |
|-|-|
| Agents: the server hosting every pane, the `herdr-agent-state.sh` hook, `herdr agent list/wait`, `desk` (`herdr --remote mini`), `resume_agents_on_restore` | `hc` terminals under `com.jkrumm.herdr-core`, Claude's native OSC 7501 reports, `hc wait --children`, the Herdr app on the MacBook (`ssh -t mini hc` without it), `hc-resume` over the `jk.claude.*` labels |
| Jobs: `herdr-reap`, `herdr-events`, the supervised `sh.brew.herdr` boot path (`herdr-server-start.py`), the phone bridge | `hc-reap`, `hc-events`, `com.jkrumm.herdr-core` (starter) and `make herdr-core-update`, Herdr mobile |
| Files: `~/.config/herdr`, `herdr/`, `config/herdr/config.toml`, the `herdr-*` scripts and `make herdr-*` targets, the heartbeat `herdr` component and its two `doctor.sh` checks, the overview pane, `make herdr-groups` | `config/herdr-app/` (layout, mods, themes, `groups.json`), `make herdr-core-setup` / `herdr-app-setup`, the `core` heartbeat component and `section_core`, the app's sidebar dots and agents list, `jk-spaces` folders |

`~/.config/herdr` was archived to `~/.local/share/herdr-classic-archive/` rather than deleted.

## Upstream state (2026-10-31)

agw research run `01a191f9-802c-75f1-ab6a-b3914a286ec5` (deep, 39/39 citations grounded, 78 pages). It covers
herdr-core #13/#15 (resume: closed / open, unanswered), herdr-app #207 (no auto-update switch, open), #219 (quit kills
an app-started core, open, no fix version), phone clients and the cadence. Ovis, Nenu and several web UIs are classic-era. Earlier runs: `01a19101` (evaluation),
`01a19165` (ecosystem).

| herdr-core | Date | | herdr-app | Date |
|-|-|-|-|-|
| 0.1.18 (running) | 2026-11-04 | | | |
| 0.1.17 | 2026-11-02 | | | |
| 0.1.16 | 2026-10-31 | | | |
| 0.1.15 | 2026-10-30 | | 0.1.10 (`core_min` 0.1.11) | 2026-10-30 |
| 0.1.14 | 2026-10-29 | | 0.1.9 | 2026-10-30 |
| 0.1.13 | 2026-10-29 | | 0.1.8 | 2026-10-30 |
| 0.1.12 | 2026-10-26 | | 0.1.7 | 2026-10-29 |
| 0.1.11 | 2026-10-26 | | 0.1.6 | 2026-10-29 |
| 0.1.10 | 2026-10-23 | | 0.1.5 | 2026-10-27 |

## How the core runs now

Core 0.1.18 and later is upstream's own app. Everything below follows from that one fact; there is no wrapper, launcher,
pin or nightly updater of ours around it any more (history at the end of this section).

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
every terminal, then `launchctl kickstart gui/<uid>/com.jkrumm.herdr-core`). Protection is structural: the mini's core is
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

**History.** 0.1.15 (2026-10-31): the design held. A launcher as the job's program, the Homebrew formula's core as its
child, terminals attributed to the launcher (scratch-core evidence: `responsible_path` was the launcher), one Full Disk
Access grant that survived core swaps. 0.1.17 (2026-11-02): every holder re-execs with a responsibility disclaimer, so
terminal programs take their holder's identity and the launcher's grant never covered them (the cause of the endless
"herdr-core möchte auf Daten aus anderen Apps zugreifen" dialogs), and a macOS `serve` detaches into its own one-shot
launchd job (incident 2026-11-04: the KeepAlive job looped `spawn scheduled`, `runs` in the thousands, while an orphan core
answered; worked around with a launcher env variable, a lock-reclaiming launcher, a client guard and a version-pinned
nightly updater). 0.1.18 (2026-11-04): the core ships its own identity, `Herdr Core.app`, the official installer and
`hc update`; the workaround stack was deleted.

## Core restarts, classified

Read-only audit of 2026-11-14 (Issue 1104). **Of the 18 `stream ended (core restart?)` lines in `~/Library/Logs/hc-resume.log`
since 2026-10-31, 8 are `hc-resume` restarting itself and 10 are core-side. None is an app-triggered update, and
none can be shown to be one: recovery after an app-triggered update was never measured.**

Sources: `hc-resume.log`, `hc-events.log`, `herdr-core-update.log`, `herdr-core.log`, the event journal
(`~/.local/share/herdr-events/*.jsonl`: `created`, `labels`, `lost`, `foreground` records), `last reboot`, `git log`.
Times are UTC. *Labeled* = terminals alive 5 s before the event that carried `jk.claude.session`, rebuilt from the journal
(not available before the recorder started at 2026-10-31T16:56:30Z). *Resumed* = `resume` lines until the next event. A
label survives its Claude exiting, so *labeled* is an upper bound: on 2026-11-01 it was 12 against 6 live sessions.

**The 8 false events are a logging bug.** `hc-resume` closes its link on SIGTERM and the loop then prints the same line
(`scripts/hc-resume.ts:236-246`, `:365`). Every deploy that changes the script (`agent-refresh.sh` since 2026-11-02, a manual
restart before) writes a "core restart" line, then `hc-resume started pid=…` under a second later. A real core restart is
followed by `no core:` lines or `resume` lines, never by a new pid, and `hc-events.log` shows the same stream ending.

| # | UTC | Cause class | Labeled | Resumed | Evidence |
|-|-|-|-|-|-|
| 1 | 10-31 15:39:14 | hc-resume restart (inferred) | n/a | 0 | New pid 0.25 s later. Unknown: no recorder yet; `hc-resume` was being written (commit 9f89240 at 15:39:45) |
| 2 | 10-31 15:51:39 | hc-resume restart (inferred) | n/a | 0 | Same signature, same missing recorder |
| 3 | 10-31 15:54:42 | hc-resume restart (inferred) | n/a | 0 | Same; commit 27ae8a8 follows at 15:54:53 |
| 4 | 10-31 18:49:18 | hc-resume restart | 6 | 0 | New pid 0.5 s later; `hc-events` (up since 16:56:30) logged no stream end; commit f37595e touched `hc-resume.ts` at 18:38 |
| 5 | 11-01 15:02:59 | host reboot (macOS update) | 12 | 6 | `last`: shutdown 15:02, boot 15:14; `herdr-core-resume-pre-reboot-20261101-1554.tsv` names 6 live sessions, the same 6 terminals resumed at 15:20:40: **6 of 6** |
| 6 | 11-02 03:15:14 | nightly updater, 0.1.15 to 0.1.16 | 41 | 2 | `herdr-core-update.log`: "core restarted: pid 3682 -> 24972", "39 terminals kept their pids". Unknown: why t7 and t12 were at a shell (not the restart: programs were kept) |
| 7 | 11-02 09:40:47 | hc-resume restart | 46 | 4 | New pid 0.5 s later; commit 05126dd (09:40:07) restarts a loaded `hc-resume` whose script changed. The new process resumed every terminal found at a login shell, t7 and t12 again |
| 8 | 11-04 03:15:13 | nightly updater, 0.1.16 to 0.1.17, failed | 24 | 1 | Update log "FAILED: core 0.1.17 up: not ready after 60s" at 03:16:24; `hc-events` "no core" until 03:23:15, `hc-resume` resumed t11p at 03:15:44: the two checks disagreed for 8 minutes |
| 9 | 11-04 13:35:43 | unknown, core side | 13 | 4 | 30 terminals' foreground went null; "herdr-core is not running" until 13:41:15 (resumes 13:41:15-18). Not the updater (log has 03:15 only). Unknown: the core's exit status or the command that ended it |
| 10 | 11-04 14:13:15 | unknown, core side | 13 | 1 | Same signature, down until 14:19:17. `herdr-core.log`: the launcher SIGTERMed a core.lock holder (logged 15:18:49 local, 14:18:49Z). t8 resumed with a new session id |
| 11 | 11-04 14:20:36 | unknown, core side | 13 | 0 | Foreground null on 30 terminals, no `no core:` line, core back within a second. Unknown: what ended it |
| 12 | 11-04 14:38:58 | unknown, core side | 11 | 0 | `hc-events` closed within 3 ms; `recorder.snapshot` seq 0. Unknown: what ended it |
| 13 | 11-05 21:02:50 | unknown, core side | 24 | 10 | 37 foreground nulls; "herdr-core is not running" until the 21:05:47 deploy of f683ca2 restarted both daemons; 10 resumes at 21:05:49-50. Not the updater ("up to date" at 03:15). Unknown: core exit status |
| 14 | 11-05 22:05:44 | hc-resume restart | 25 | 2 | Commit 25f15f4 at 22:05:39, new pid 0.9 s later; t16m and t14d came from the new process's first snapshot |
| 15 | 11-05 22:06:52 | hc-resume restart | 26 | 0 | Commit 29368bd at 22:06:48, new pid 0.7 s later |
| 16 | 11-13 07:00:35 | owner update (`make herdr-core-update`) | 18 | 18 | Terminal `core-update` created 07:00:33.6, stream ends 1.9 s later; "no launchd-born core" 07:00:36-07:01:37 (a stray core). The 18 resumes at 07:02:08 follow the repair `hc server stop`, which ended the programs the update had kept (§How the core runs now): **18 of 18** |
| 17 | 11-13 07:07:49 | owner repair test (`hc server restart`) | 19 | 0 | Terminal `restart-test` created at the same ms; programs kept, nothing to resume. "No launchd-born core" until `core_up` accepted `hc --hc-launchd` (0e753eb, 07:09:09) | <!-- cli-refs: ignore -->
| 18 | 11-13 20:56:37 | hc-resume restart | 16 | 0 | Commit 4790c5f at 20:55:40, new pid 0.5 s later |

Two recovery events have no stream-ended line:

| UTC | Cause class | Labeled | Resumed | Evidence |
|-|-|-|-|-|
| 11-05 21:24:55 | unknown, holders replaced | 25 | 15 | 36 `lost` records (`holder_lost`) within 1 s; the stream stayed up, so `hc-resume` logged nothing but resumed 15 terminals at 21:25:01. 10 labeled terminals not resumed, no skip line says why. Unknown: what replaced the holders (4005127, the Herdr Core.app switch, was committed 20 minutes later) |
| 11-13 ~18:00 | host reboot (kernel panic) | 27 | 25 | `last reboot` 19:01 CET; `hc-resume` died with the host (no line), started 18:09:20; 25 resumes in 9 ms at 18:09:30. The 2 not resumed (t20s, t23k) have no record after boot: **25 of 27** |

**Reading it.**
- Core-side: 1 host reboot, 2 nightly-updater restarts (retired 2026-11-05), 2 owner restarts, 5 unknown (rows 9-13, all on the
  0.1.17 days before `Herdr Core.app`). Launchd keeps no exit history, so a crash respawn cannot be told from a kill:
  rows 9-13 stay unknown until the core's exit status is logged.
- Complete resume counts exist for three events: 6 of 6, 18 of 18, 25 of 27. Rows 9-13 and the 21:24:55 event cannot be
  scored: labeled terminals that were not resumed may have been live and kept, or idle and stale, and the log cannot say.
- Row 16 is the nearest case to an app-triggered update: the core restarted without a reboot and came up as a stray.
  `hc-resume` refused to join it, as designed, and nothing recovered until a hand repair.

**Closing line: recovery after an app-triggered update is unproven.** No event in the record is one (the app's own
updater log lives on the MacBook; the mini holds no trace of it, and the MacBook app's 0.1.13 to 0.1.15 update on 2026-11-13 moved
neither core), and the closest measured case, row 16, needed the owner. The one line that makes the next event measurable
belongs in `hc-resume` on every snapshot, restart or not: `snapshot: core=<version> terminals=<n> labeled=<k> at_login_shell=<m>`;
`at_login_shell` is the number that needed resuming, which today has to be guessed from `labeled`. Not added here
(`docs/incident-2026-11-13-mini-panic.md`, standing constraint 4).

## Desktop layout (MacBook)

`make herdr-app-setup` converges the app onto `config/herdr-app/`. It's idempotent, and needs the window open to switch the layout and open spaces. It ends by switching layouts away and back, the only reload that picks up edits inside a symlinked mod folder.

| Piece | Source | Lands as |
|-|-|-|
| `jk` layout: the shipped `main` with `jk-spaces` instead of spaces + agents, `jk-tabs` as the tab bar, `jk-pane` as the pane header, `jk-status` as the bar beside `jk-glance`'s bar block (the `status` row of the work column: `glance-bar`, 735 px, props `{ "bar": true }`, then `status-bar`, `jk-status`; the sidebar has no glance block, so the spaces list has the room) (no right-hand columns, no `cmd-shift-b` / `cmd-alt-b` keys), theme `one-zinc-{light,dark}` following the system | `config/herdr-app/layouts/jk.json` | symlink |
| `jk-spaces`: Herdr's `spaces` mod (Apache-2.0) plus folders. Folders come from **`config/herdr-app/groups.json`**, the taxonomy classic herdr's sidebar used. A space joins the group naming its repo (worktrees follow their repo), the rest go to the fallback (`OTHER`). Folders fold (state in the app), a folded folder shows ● when a space in it needs you. A row is a status dot plus the name: filled while an agent works, is blocked or just finished, a dim ring while its agents are all idle; hovering the dot names the state. Mini spaces take their status from the mini core's terminals, most urgent wins: no letter avatar, no folder colors, no git tail, dense rows (19 px, 17 px under a worktree, a 6 px indent, 18 px folder headers) so every space shows without scrolling, this computer labelled `MacBook` | `config/herdr-app/mods/jk-spaces/` | symlink |
| `jk-status`: one compact chip per machine (icon, CPU %, RAM %; whole numbers in fixed 28 px cells, red from 85 %; CPU and RAM read every 5 s via `exec … { on }`, memory used = active + wired + compressed); the name, GiB and the mini's load are the tooltip and the click popup (history, top processes). The mini's chip adds a third figure, its load as a percent of the factory's admission ceiling, read from `shared("jk.factory.glance")` (`items[key=load]`, dropped when the factory has no answer or it is stale; amber from 75 %, red at the ceiling or when the factory's tone is bad). Claude usage per account (`5h/7d`, or the weekly figure alone for an account with no five-hour window, uncolored by quota, then `∑<pool>`: the statusline's plan-weighted 7-day use across accounts, also in the usage popup's header; dim when stale (over 30 min) or without a sample, with the sample age beside an aging or stale account; freshness is required from claude-account usage --json (no fallback), `login` when auth failed), every 60 s from `claude-account usage --json`, which reads its local quota cache only (the MacBook's includes the mini's samples). Bottom right: Uptime Kuma `▲up ▼down` over every active monitor (down count red, the down names on hover), every 60 s from Argo's `/uptime-kuma/monitors` (read on the mini with `secrets-run`, groups and paused monitors excluded). It shares its row with the glance bar, so it measures its own width (`on_size_change`) and drops what does not fit in this order: the palette hint, the other machines, the `⚠` login chip, Kuma, the quota; the "needs you" chip is the glance bar's | `config/herdr-app/mods/jk-status/` | symlink |
| `jk-glance`: the factory's items in the status bar (`Needs you`, `Working`, `Waiting`, `Queued`, `Shipped`, `Prod`, host CPU/RAM/Load, `Health`), each opening a popover on a click; the contract is software-factory `integrations/herdr/README.md`. One poll every 15 s: a single call on the mini reads `factory read needs`, `factory read overview`, `factory read issues --state all --limit 40` and `factory read sessions --live` (token through `secrets-run`, never argv) and the Console base URL from `FACTORY_CONSOLE_URL` in the mini's `~/.config/factory/env`. Each part keeps its last good answer; 2 min without one dims the block. Popover rows open the Console with `open` on this computer; with the URL unset the rows are inert and the tooltip says so. The Issues and sessions reads feed `shared("jk.factory.terminals")` (the header feed `jk-pane` shows): published only when both came from the same good poll and the map changed. The mod and its test live in the software-factory repo (`integrations/herdr/`, README there is the contract); `herdr-app-setup.sh` links it from `$FACTORY_DIR` (default `~/SourceRoot/software-factory`); with no checkout (the MacBook) `scripts/herdr-glance-sync.sh` pulls the live release's copy through the core (`hc exec --on mini tar`, no `ssh mini`, no 1Password) into `~/.local/share/herdr-app/jk-glance`: it compares `main.js` + `mod.json`, runs `herdr-app check` on a copy, swaps only if that passes (a failure leaves the running copy and exits 1 with the reason) and reloads the layout (`layout.switch main` then `jk`) when the app answers. It runs on every `make herdr-app-setup` and after every factory deploy: the factory's `deploy.sh` starts the mini's `~/.config/factory/post-deploy` (a link to `scripts/factory-post-deploy.sh`, installed by `make setup` on the mini), which calls `ssh iumac herdr-glance-sync` and always exits 0 (an unreachable MacBook converges on the next deploy or `make herdr-app-setup`). Rollback: remove `~/.config/factory/post-deploy` | software-factory `integrations/herdr/jk-glance/` | symlink |
| `jk-details`: the popup behind a click (it opens with its bottom edge 10 px above the clicked field, centered on it; the card measures itself, remembers its height per kind and re-places itself once when the guess was off, so a growing or shrinking content always sits right) on a machine (15-min CPU and memory history plus the top 10 processes on that machine, live) or on the usage (each account's plan as Anthropic now names it: Max 5x = Max, Max 20x = Ultra since 2026-10-30; 5-hour and 7-day % with reset countdown and clock time; a note with the age when the data is aging (over 10 min) or stale (over 30 min), or the login expired). The process table has a fixed height, so the popup doesn't jump when it loads | `config/herdr-app/mods/jk-details/` | symlink |
| Claude problems: `jk-status` reads **`claude-account health --json`** every 5 min: login and quota health of both machines (the peer read through its core, ssh as fallback; an unreadable login is a warn), each problem with its fix command. It's the same source Tinycast reads; the app implements no quota or expiry logic of its own. Any row that isn't ok adds a `⚠ <id>·<machine>` chip (amber warn, red fail). The usage popup lists them under their account, with a **Re-login** button that runs the row's `fix` detached, only when it is exactly `claude-relogin <id> --machine macbook\|mini` (§Re-login in `docs/claude-accounts.md`) | `jk-status`, `jk-details` | — |
| `jk-tabs` + `jk-new`: clones of the shipped `tabs` and `new-menu` (0.1.11; `mod.clone`). The only change in `jk-tabs` is that + opens `jk-new`; `jk-new` lists only the four Claude launchers from `config/herdr-app/programs.json` (`c` Opus medium, `ch` Opus high, `cs` Sonnet high, `cf` Fable medium), in that order. Each entry runs `zsh -ic <launcher>`, so the installed check also passes on the mini, where remote checks find executables only and not shell functions. `programs.json` can add entries but cannot hide the built-in agents (a `null` run is rejected, an empty one is ignored), hence the clone. Re-clone after an app release changes either shipped mod | `config/herdr-app/mods/jk-{tabs,new}/`, `config/herdr-app/programs.json` | symlink |
| `jk-pane`: a clone of the shipped `pane` header (0.1.13), set in `layouts/jk.json` (`pane.header.content.mod`). In a terminal with an entry under `shared("jk.factory.terminals")` (key `mini/<terminal id>`, what a mini terminal's `PaneInfo.terminal` reads at runtime) the header says what that agent is about: icon, `#<issue>` (a non-lead adds its role, a session without an Issue shows only the role), the Issue's title, its phase, its summary; program name and folder are hidden. The tooltip has title, summary, repo, role and folder. `jk-glance` publishes that feed; a terminal without an entry keeps the shipped header, one line at 30 px | `config/herdr-app/mods/jk-pane/` | symlink |
| `jk-keys`: headless key commands, no UI. `jk-keys.brain-note` (bound to `cmd-e`) runs `scripts/brain-note.sh` for the focused terminal's repo as a peek over the tab (`hc run --bg --rm`, then `terminal.peek`; a terminal on another machine starts it there). It sits in `jk.json` as a zero-width block because `<mod>.<command>` reaches shown copies only. `scripts/herdr-app-keys.sh` binds the key in `keys.json` (jq merge: only our binding, an owner's binding on the same key wins) | `config/herdr-app/mods/jk-keys/` | symlink |
| Themes `one-zinc-*`: the terminal palette (`docs/theme.md`) plus a `colors` map for the chrome taken from basalt-ui's semantic tokens (background, card, sidebar, border, accent: the oklch values converted to hex), so sidebar, bars and popups read as basalt-ui rather than derived darker. `basalt-ui-*` is the Blueprint palette, converted from `config/ghostty/themes/` | `config/herdr-app/themes/` | symlink, pickable in Settings |
| Spaces shutterflow, ShutterflowOps, tinycast-extensions, finances, dotfiles | `SPACES` in `scripts/herdr-app-setup.sh` | `herdr-app do space.new`, skipped when one already works in that folder |
| Mini spaces: one per repo the mini core's terminals sit in, plus one per `groups.json` member that exists on the mini except `noMiniSpace` (label resolved to `~/SourceRoot/<name>` or `~/IuRoot/<name>`; the member `IuRoot` is the work root), filed into the same folders | the mini core's terminal cwds, `groups.json` | `space.new --machine mini`, skipped when already open. Spaces only, no agents |

A new repo gets its folder through one line in `groups.json`. Revert to stock with `herdr-app do layout.switch --name main`. The theme picker in Settings overrides the layout's theme.

## Ecosystem notes (2026-10-31)

A snapshot from agw research run `01a19165` (deep, partial: 22/34 citations grounded, so treat repo names and star counts as leads). The scene is days old: about 68 `herdr-mod` and 36 `herdr-layout` repos, mostly one to five commits.

| Pattern | Seen in | Status here |
|-|-|-|
| Folders over spaces | jankeesvw/herdr-space-folders (unlicensed), ejklock/herdr-workspaces | Done our way in `jk-spaces`, from `groups.json` |
| One status bar with machine load and plan usage | DanielFGray/herdr-config, berkeatac/herdr-usage-bar, kvkenyon/herdr-quota | Done in `jk-status`. Ours reads `claude-account`'s cache; theirs read the keychain and call the API |
| Click-through detail popup | DanielFGray (same mod, `props.panel`) | Done in `jk-details` (a separate mod). None of the public mods shows top processes |
| Agents visible, helpers hidden | Workers as unlabelled children (fact 2) | A visible agent is a tab; a hidden child has none and shows nowhere in the app (the jk layout replaces the agents mod). Children are visible through `rd agents` / `hc ls --json` (`parent`, `hidden_finished`) |
| Light chrome as a design, not a palette | ritiksahni/herdr-linen | Basalt tokens in the theme `colors` |
| Import classic workspaces into the app | CiprianSpiridon/herdr-migration (claims conversation resume; **unverified**) | Not used: classic sessions are not carried over |
| Resume after a reboot | herdr-agent-resume stopgap in herdr-core #13 (SessionStart hook → labels, a key types `claude --resume`) | Same idea as ours, triggered by events instead of a key |
| Phone client on herdr-core | Herdr mobile | Herdr mobile and Hermes |

The official `herdrdev/herdr-layout-examples` (board, call, chat, code, mission, pasture, threads, tmux-prefix) is the best API tour; several of its controls are decorative. App telemetry is on by default; `HERDR_TELEMETRY=0` or `DO_NOT_TRACK=1` turns it off (`~/.config/herdr-app/AGENTS.md`).
